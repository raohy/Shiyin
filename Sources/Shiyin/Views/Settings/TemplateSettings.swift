import SwiftUI
import UniformTypeIdentifiers

// MARK: 模板（R6.2）

struct TemplateSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.defaultTemplateKey) private var defaultTemplate = "general"
    @State private var selection: String?
    @State private var draft: TemplateDefinition?
    @State private var draftName = ""

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                List(selection: $selection) {
                    ForEach(model.templates) { template in
                        HStack {
                            Text(template.displayName)
                            Spacer()
                            if template.id == defaultTemplate { Text("默认").font(.caption).foregroundStyle(.secondary) }
                        }
                        .tag(template.id)
                        // 右键（R100）：复制、设为默认、删除（自订的才有）
                        .contextMenu {
                            Button("复制") { create(from: template) }
                            Button("设为默认模板") { defaultTemplate = template.id }.disabled(defaultTemplate == template.id)
                            if !template.builtin {
                                Divider()
                                Button("删除…", role: .destructive) { confirmDelete(template) }
                            }
                        }
                    }
                }
                HStack {
                    Button("添加", systemImage: "plus") { create(from: nil) }
                    Button("复制", systemImage: "plus.square.on.square") {
                        // 复制正在编辑的内容（包括还没存的修改）
                        create(from: model.templates.first { $0.id == selection }, definition: draft)
                    }
                    .disabled(selection == nil)
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
            .frame(minWidth: 170, maxWidth: 200)
            editor
                .frame(minWidth: 380)
        }
        // 换模板或关掉设置时，没按「保存」的修改也存起来，不要无声丢掉
        .onChange(of: selection) { old, id in
            saveIfChanged(old)
            load(id)
        }
        .onAppear { if selection == nil { selection = model.templates.first?.id } }
        .onDisappear { saveIfChanged(selection) }
    }

    @ViewBuilder
    private var editor: some View {
        if let template = model.templates.first(where: { $0.id == selection }), let shown = draft {
            // 不用 Binding($draft)：点清单的空白处清掉选中时 draft 先变 nil，还在画面上的多行输入框更新绑定时
            // 会强制解开而当掉（2026-11-25 验 design §86 时发现）
            let binding = Binding<TemplateDefinition>(get: { draft ?? shown }, set: { draft = $0 })
            // 字段的名称写在框的上面、字靠左（design §86、R112.2）：不用 Form 默认的「左边标签、字靠右」
            Form {
                // 内置模板不能改：说明放最上面、给一颗复制的按钮（R112.1；原本在最下面，要卷才看得到）
                if template.builtin {
                    Section {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: "lock").foregroundStyle(.secondary).accessibilityHidden(true)
                            Text("内置模板不能修改。按「复制一份来改」，就能改段落、加自订段落。")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("复制一份来改") { create(from: template, definition: draft) }
                                .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                        }
                    }
                }
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        SheetFieldLabel(String(localized: "名称"))
                        // 分组的 Form 里单行输入框的字默认靠右
                        TextField("", text: $draftName, prompt: Text("模板名称")).textFieldStyle(.sheetCompact)
                            .labelsHidden().multilineTextAlignment(.leading)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SheetFieldLabel(String(localized: "用途说明"))
                        SheetTextEditor(placeholder: String(localized: "例如：周会、项目会议用"), text: binding.description, height: 54)
                    }
                }
                .disabled(template.builtin)
                Section {
                    ForEach(TemplateDefinition.builtinSections, id: \.id) { section in
                        Toggle(section.label, isOn: Binding(
                            get: { binding.wrappedValue.sections.contains(section.id) },
                            set: { on in
                                if on { binding.wrappedValue.sections.append(section.id) }
                                else { binding.wrappedValue.sections.removeAll { $0 == section.id } }
                            }))
                    }
                } header: {
                    Text("要产生的段落")
                } footer: {
                    Text("关掉「议题详细」时，记录里没有议题：播放条上没有议题带，心智图改用摘要。")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(template.builtin)
                Section {
                    if binding.wrappedValue.custom.isEmpty {
                        Text("还没有自订段落。").foregroundStyle(.secondary)
                    }
                    ForEach(binding.wrappedValue.custom.indices, id: \.self) { i in
                        let custom = binding.custom.safe(i, fallback: .init(title: "", instruction: ""))
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                SheetFieldLabel(String(localized: "段落名称"))
                                Spacer()
                                Button { binding.custom.remove(i) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .help("移除这个段落")
                                    .accessibilityLabel("移除这个段落")
                            }
                            TextField("", text: custom.title, prompt: Text("例如：风险")).textFieldStyle(.sheetCompact)
                                .labelsHidden().multilineTextAlignment(.leading)
                            SheetFieldLabel(String(localized: "要写什么")).padding(.top, 4)
                            SheetTextEditor(placeholder: String(localized: "例如：列出讨论中提到的风险、负责人和期限。可以分行，用 - 条列。"),
                                            text: custom.instruction)
                        }
                        .padding(.vertical, 4)
                    }
                    Button("添加自订段落", systemImage: "plus") { binding.wrappedValue.custom.append(.init(title: "", instruction: "")) }
                } header: {
                    Text("自订段落")
                } footer: {
                    Text("每个自订段落是会议记录里的一节，整理工具照「要写什么」写成条列；负责人、期限这类待办，请打开上面的「待办」。")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(template.builtin)
                Section("额外指示（选填）") {
                    SheetTextEditor(placeholder: String(localized: "给整理工具的其他要求，例如：金额、数字照原文写。可以分行。"), text: binding.instruction)
                }
                .disabled(template.builtin)
                HStack {
                    Spacer()
                    Button("设为默认模板") { defaultTemplate = template.id }.disabled(defaultTemplate == template.id)
                    if !template.builtin {
                        Button("删除…", role: .destructive) { confirmDelete(template) }
                        Button("保存") {
                            model.saveTemplate(TemplateRecord(id: template.id, name: draftName.isEmpty ? String(localized: "未命名模板") : draftName,
                                                              builtin: false, definition: binding.wrappedValue.jsonString()))
                        }
                        .primaryActionStyle()
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            Text("选一个模板").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func load(_ id: String?) {
        guard let template = model.templates.first(where: { $0.id == id }) else { draft = nil; return }
        draft = template.definition(for: .interface)
        // 内置模板不能改、不会存档：简体界面显示简体（design §48.2）
        if template.builtin, MeetingLanguage.simplifiedInterface { draft = draft?.mappingText(ChineseScript.toSimplifiedUI) }
        draftName = template.displayName
    }

    /// 自订模板有改过就存档
    private func saveIfChanged(_ id: String?) {
        guard let template = model.templates.first(where: { $0.id == id }), !template.builtin, let draft else { return }
        let name = draftName.isEmpty ? String(localized: "未命名模板") : draftName
        guard draft != template.definition(for: .interface) || name != template.displayName else { return }
        model.saveTemplate(TemplateRecord(id: template.id, name: name, builtin: false, definition: draft.jsonString()))
    }

    /// 删除自订模板：会丢资料，先确认（R160.4、拾音样式 R160.1）
    private func confirmDelete(_ template: TemplateRecord) {
        AppDialog.present(ConfirmRequest(id: "deleteTemplate:\(template.id)", title: String(localized: "删除模板「\(template.displayName)」？"),
                                         message: String(localized: "已经整理好的会议记录不会变。删掉的模板不能复原。"),
                                         confirmTitle: String(localized: "删除")) {
            // 删掉的是默认模板的话，默认改回一般会议，不然新会议会指到不存在的模板
            if defaultTemplate == template.id { defaultTemplate = "general" }
            model.deleteTemplate(template.id)
            if selection == template.id || selection == nil { selection = model.templates.first?.id }
        })
    }

    private func create(from source: TemplateRecord?, definition edited: TemplateDefinition? = nil) {
        let id = "custom-\(UUID().uuidString.prefix(8))"
        // 没给编辑中的内容（右键的「复制」）时，复制画面上看到的：简体界面的内置模板转成简体（同 select，Windows 巡检时发现）
        let shown = source.map { template -> TemplateDefinition in
            let definition = template.definition(for: .interface)
            return template.builtin && MeetingLanguage.simplifiedInterface ? definition.mappingText(ChineseScript.toSimplifiedUI) : definition
        }
        let definition = edited ?? shown
            // 新模板默认有议题（R113.1）：没有议题时播放条上没有议题带
            ?? TemplateDefinition(description: "", sections: ["summary", "decisions", "actionItems", "topics"], custom: [], instruction: "")
        model.saveTemplate(TemplateRecord(id: id, name: source.map { String(localized: "\($0.displayName)（副本）") } ?? String(localized: "新模板"), builtin: false,
                                          definition: definition.jsonString()))
        selection = id
    }
}
