import SwiftUI

/// 主窗口侧栏的「词汇」（R129、R138、design §103、§110）：清单为主——页眉、找或添加的框、群组那一排、词的清单。
/// 点一下选、⌘／⇧ 多选、双击就地改；Return 改名、Delete 删除、↑↓、⌘A、Esc；右键和滑过出现的「⋯」同一份菜单
struct GlossaryPage: View {
    @Environment(AppModel.self) private var model
    @FocusState private var findFocused: Bool
    @FocusState private var listFocused: Bool
    @FocusState private var termFocused: Bool
    /// ⇧ 点击、⇧↑↓ 从这一列算起
    @State private var anchor: Int64?
    @State private var hovered: Int64?
    @State private var plusHovered = false
    /// 清单卡片的宽度：决定分几栏（design §110）
    @State private var listWidth: CGFloat = 0
    /// 就地改一个词（R100）：双击、Return、右键「重命名…」
    @State private var editingTerm: Int64?
    @State private var termText = ""
    /// 群组的添加、改名弹窗（design §100.3）
    @State private var groupSheet: RenameTarget?
    @AppStorage(AppSettings.glossarySortKey) private var sort = "added"
    /// 「建议加入」默认只列前几条，展开了就记住（R160.18）
    @AppStorage(AppSettings.glossarySuggestionsExpandedKey) private var suggestionsExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 页面和设置页共用的说明
    static var description: String { String(localized: "系统名、产品名、人名的正确写法。转录时当成提示，整理时也会参考。") }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    findField(proxy)
                    toolbarRow
                    suggestions
                    list(proxy)
                    company
                    promptPreview
                }
                .padding(.horizontal, 28)
                .padding(.top, 24)
                .padding(.bottom, 32)
                // 清单是分栏的格子，比其他页面宽（宽的窗口排到 4 栏）
                .frame(maxWidth: 1040, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // 文字按钮、图标用一般的字色（R128.6）
        .tint(Color.primary)
        .navigationTitle(MeetingLanguage.ui(zh: "词汇", en: "Glossary"))
        .toolbar { SettingsToolbarItem() }
        // 打开这页时更新公司词汇表（R53.1）
        .task { await EnterpriseServer.shared.refreshGlossary() }
        .sheet(item: $groupSheet) { RenameSheet(target: $0).environment(model) }
        // 词被删掉了：选中里拿掉
        .onChange(of: model.glossary.compactMap(\.id)) { _, ids in
            let alive = Set(ids)
            if !model.glossarySelection.isSubset(of: alive) { model.glossarySelection.formIntersection(alive) }
        }
    }

    // MARK: 页眉

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(MeetingLanguage.ui(zh: "词汇", en: "Glossary")).contentTitleFont(26).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !model.glossary.isEmpty {
                    Text("\(model.glossary.count) 个词").font(.callout).foregroundStyle(.secondary)
                }
                FloatingMenuDropdown(name: String(localized: "更多"), chevron: false, help: String(localized: "导入、导出、群组")) {
                    moreEntries
                } content: {
                    Image(systemName: "ellipsis").frame(width: 18, height: 18)
                }
                .foregroundStyle(.secondary)
            }
            Text(Self.description).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 页眉的「⋯」：导入、导出；看着群组时多改名、删除群组
    private var moreEntries: [MenuEntry] {
        var items: [MenuEntry] = [
            .action(String(localized: "从文件导入…"), icon: "square.and.arrow.down") { importFile() },
            .action(groupId.flatMap(model.glossaryGroupName).map { String(localized: "导出「\($0)」…") } ?? String(localized: "导出…"),
                    icon: "square.and.arrow.up", enabled: !inFilter.isEmpty) { exportFile() },
        ]
        if let id = groupId {
            items += [.divider,
                      .action(String(localized: "重命名群组…"), icon: "pencil") { groupSheet = .glossaryGroup(id) },
                      .action(String(localized: "删除群组…"), icon: "trash", destructive: true) { model.confirmDeleteGlossaryGroup = id }]
        }
        return items
    }

    // MARK: 找或添加（R138.2）

    private func findField(_ proxy: ScrollViewProxy) -> some View {
        let query = Binding(get: { model.glossaryQuery }, set: { model.glossaryQuery = $0 })
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                // 粘贴好几行时保留换行（R94.1），Return 是送出
                TextField("找词或添加", text: query, prompt: Text("找词，或打新的词按 Return 加入"), axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($findFocused)
                    .onSubmit { submitFind(proxy) }
                    .onExitCommand { model.glossaryQuery = "" }
                if !model.glossaryQuery.isEmpty {
                    Button { model.glossaryQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("清除").accessibilityLabel("清除")
                }
            }
            .font(.system(size: 15))
            .focusEffectDisabled()
            .sheetFieldBox(focused: findFocused)
            .background {
                // ⌘F 到这个框（R129.4）
                Button("搜索") { findFocused = true }.keyboardShortcut("f").hidden()
            }
            if let hint = model.glossaryFindHint(model.glossaryQuery) {
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func submitFind(_ proxy: ScrollViewProxy) {
        let picked = model.submitGlossaryFind(group: groupId)
        anchor = picked.first
        if let first = picked.first { proxy.scrollTo(first, anchor: .center) }
    }

    // MARK: 群组那一排、选了好几个时的那一排（R138.3、R138.4）

    private var toolbarRow: some View {
        HStack(alignment: .center, spacing: 8) {
            if checked.count > 1 {
                selectionBar
            } else if model.glossaryGroups.isEmpty {
                // 还没有词时用不到群组
                if !model.glossary.isEmpty {
                    Button("添加群组…") { groupSheet = .newGlossaryGroup([]) }.buttonStyle(.borderless).font(.callout)
                }
            } else {
                FlowLayout(spacing: 6) {
                    chip(String(localized: "全部"), .all)
                    chip(String(localized: "未分类"), .ungrouped)
                    ForEach(model.glossaryGroups) { group in
                        let entries: () -> [MenuEntry] = {
                            [.action(String(localized: "重命名…"), icon: "pencil") { groupSheet = .glossaryGroup(group.id!) },
                             .divider,
                             .action(String(localized: "删除群组…"), icon: "trash", destructive: true) { model.confirmDeleteGlossaryGroup = group.id }]
                        }
                        HStack(spacing: 0) {
                            chip(group.name, .group(group.id!))
                                .floatingContextMenu(entries)
                            // 选到的群组旁边一颗「⋯」，同右键（R160.17）
                            if model.glossaryFilter == .group(group.id!) { FloatingMenuButton(entries: entries) }
                        }
                    }
                    Button { groupSheet = .newGlossaryGroup([]) } label: {
                        Image(systemName: "plus").font(.system(size: 14, weight: .light))
                            .frame(width: 26, height: 26)
                            .background(plusHovered ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .onHover { plusHovered = $0 }
                    .help("添加群组…")
                    .accessibilityLabel("添加群组…")
                }
            }
            Spacer(minLength: 0)
            if checked.count <= 1 && model.glossary.count > 1 {
                // 自己画的菜单（R105.5）：按钮写目前的排序
                let sorts = [("added", String(localized: "加入顺序")), ("recent", String(localized: "最近加入")), ("alpha", String(localized: "字母顺序"))]
                FloatingMenuDropdown(sorts.first { $0.0 == sort }?.1 ?? sorts[0].1, name: String(localized: "排序")) {
                    MenuEntry.choices(sorts.map { (value: $0.0, title: $0.1) }, selected: sort) { sort = $0 }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 14) {
            Text("已选 \(checked.count) 个").foregroundStyle(.secondary)
            FloatingMenuDropdown(String(localized: "加到群组")) { groupEntries(Array(checked)) }
            if let id = groupId, let name = model.glossaryGroupName(id) {
                Button("从「\(name)」移出") { model.setGroup(id, terms: Array(checked), on: false) }.buttonStyle(.borderless)
            }
            Button("删除…") { model.confirmDeleteTerms = Array(checked) }.buttonStyle(.borderless).foregroundStyle(.red)
            Button("取消") { clearSelection() }.buttonStyle(.borderless)
        }
        .font(.callout)
    }

    private func chip(_ title: String, _ target: AppModel.GlossaryFilter) -> some View {
        let on = filter == target
        return Button { model.glossaryFilter = target } label: {
            HStack(spacing: 4) {
                Text(title).fontWeight(on ? .semibold : .regular)
                Text("\(count(target))").foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(on ? Color.primary.opacity(0.12) : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(on ? 0 : 0.15)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: 建议加入（design §17.5）

    @ViewBuilder private var suggestions: some View {
        if !model.glossarySuggestions.isEmpty {
            let all = model.glossarySuggestions
            // 默认 5 条，自己的词汇不会被挤到下面（R160.18）
            let limit = 5
            let shownSuggestions = suggestionsExpanded ? all : Array(all.prefix(limit))
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("建议加入")
                        Text("从参加者、说话者名字、校正过的字、会议标题找到的").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if all.count > 1 {
                        Button("全部忽略") { all.forEach { model.dismissGlossarySuggestion($0.term) } }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                            .help(String(localized: "这 \(all.count) 个建议都不加，之后也不再建议"))
                        Button("全部加入") { model.addTerms(all.map(\.term).joined(separator: "\n"), group: groupId) }
                            .buttonStyle(.borderless)
                            .help(String(localized: "把这 \(all.count) 个词都加进词汇表"))
                    }
                }
                ForEach(shownSuggestions) { suggestion in
                    HStack(spacing: 8) {
                        Text(suggestion.term)
                        Text(suggestion.sourceLabel).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("忽略") { model.dismissGlossarySuggestion(suggestion.term) }.buttonStyle(.borderless).foregroundStyle(.secondary)
                        Button("加入") { model.addTerms(suggestion.term, group: groupId) }.buttonStyle(.borderless)
                    }
                }
                if all.count > limit {
                    Button(suggestionsExpanded ? String(localized: "收起") : String(localized: "再看 \(all.count - limit) 条")) {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { suggestionsExpanded.toggle() }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .font(.callout)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glossaryCard()
        }
    }

    // MARK: 清单（R138.4）

    @ViewBuilder private func list(_ proxy: ScrollViewProxy) -> some View {
        if model.glossary.isEmpty {
            Text("还没有词汇。在上面的框打字按 Return 加入；用词修正时勾选「加进词汇表」也会加到这里。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if shown.isEmpty {
            Text(model.glossaryQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "这一组还没有词汇")
                                                                                            : String(localized: "没有含「\(model.glossaryQuery)」的词汇"))
                .font(.callout).foregroundStyle(.secondary)
        } else {
            // 自动分栏（R138.4）：先由上往下排满一栏再换下一栏。栏、格都从同一份 rows 切出来（不要再读 shown：筛选、删除后长度会变）
            let rows = shown
            let columns = columnCount
            let perColumn = max(1, (rows.count + columns - 1) / columns)
            HStack(alignment: .top, spacing: 4) {
                ForEach(0..<columns, id: \.self) { column in
                    VStack(spacing: 0) {
                        ForEach(rows.dropFirst(column * perColumn).prefix(perColumn)) { term in
                            cell(term).id(term.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
            .padding(6)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
            .glossaryCard()
            .focusable()
            .focusEffectDisabled()
            .focused($listFocused)
            .onKeyPress(.upArrow) { move(-1, proxy) }
            .onKeyPress(.downArrow) { move(1, proxy) }
            // ←→ 换到隔壁栏的同一列
            .onKeyPress(.leftArrow) { move(-rowsPerColumn, proxy, clamp: true) }
            .onKeyPress(.rightArrow) { move(rowsPerColumn, proxy, clamp: true) }
            .onKeyPress(.return) {
                guard editingTerm == nil, checked.count == 1, let term = model.glossary.first(where: { $0.id == checked.first }) else { return .ignored }
                startEditing(term)
                return .handled
            }
            .onKeyPress(.escape) {
                guard editingTerm == nil, !checked.isEmpty else { return .ignored }
                clearSelection()
                return .handled
            }
            .onKeyPress(keys: ["a"]) { press in
                guard press.modifiers == .command, editingTerm == nil else { return .ignored }
                model.glossarySelection = Set(shownIds)
                return .handled
            }
            .onDeleteCommand { deleteSelected() }
        }
    }

    /// 一格：词、接着灰色小字的群组名、滑过或选到时的「⋯」
    private func cell(_ term: GlossaryTerm) -> some View {
        let id = term.id ?? -1
        let selected = checked.contains(id)
        let showsMore = hovered == id || selected
        return HStack(spacing: 6) {
            if editingTerm == id {
                TextField("词汇", text: $termText)
                    .textFieldStyle(.plain)
                    .focused($termFocused)
                    .onSubmit { saveTerm(term) }
                    .onExitCommand { editingTerm = nil }
                    // 点到别处（失去焦点）也存，同 Finder 改文件名
                    .onChange(of: termFocused) { _, focused in if !focused && editingTerm == id { saveTerm(term) } }
                    .focusEffectDisabled()
                    .sheetFieldBox(focused: termFocused, compact: true)
            } else {
                Text(term.term).lineLimit(1).truncationMode(.tail)
                    .layoutPriority(1)
                // 在哪些群组（R126.3）：灰色小字接在词后面
                let names = groups(of: term).compactMap(model.glossaryGroupName)
                if !names.isEmpty {
                    Text(names.joined(separator: MeetingLanguage.ui(zh: "、", en: ", "))).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                FloatingMenuButton { menuEntries(for: term) }
                    .opacity(showsMore ? 1 : 0)
                    .allowsHitTesting(showsMore)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(selected ? 0.11 : hovered == id ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = id } else if hovered == id { hovered = nil }
        }
        .onTapGesture { click(term) }
        // 右键：自己画的菜单（R105.5），同「⋯」
        .floatingContextMenu { menuEntries(for: term) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("双击可以修改")
    }

    /// 点一格（R138.4）：双击就地改；⌘ 加入或拿掉；⇧ 选一段；其他只选这一列。修饰键读这一下的事件
    private func click(_ term: GlossaryTerm) {
        guard let id = term.id, editingTerm == nil else { return }
        listFocused = true
        let event = NSApp.currentEvent
        if event?.clickCount == 2 {
            model.glossarySelection = [id]
            startEditing(term)
            return
        }
        let modifiers = event?.modifierFlags ?? []
        var selection = model.glossarySelection
        if modifiers.contains(.command) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            anchor = id
        } else if modifiers.contains(.shift), let from = anchor, let a = shownIds.firstIndex(of: from), let b = shownIds.firstIndex(of: id) {
            selection = Set(shownIds[min(a, b)...max(a, b)])
        } else {
            selection = [id]
            anchor = id
        }
        model.glossarySelection = selection
    }

    /// ↑↓ 照顺序换选中、←→ 换栏（clamp：隔壁栏没有这一列时停在原地），⇧ 加选
    private func move(_ delta: Int, _ proxy: ScrollViewProxy, clamp: Bool = false) -> KeyPress.Result {
        guard editingTerm == nil, !shownIds.isEmpty else { return .ignored }
        let current = anchor.flatMap { shownIds.firstIndex(of: $0) } ?? (delta > 0 ? -1 : shownIds.count)
        let target = current + delta
        if clamp && (target < 0 || target >= shownIds.count) && current >= 0 && current < shownIds.count { return .handled }
        let id = shownIds[min(max(target, 0), shownIds.count - 1)]
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { model.glossarySelection.insert(id) } else { model.glossarySelection = [id] }
        anchor = id
        proxy.scrollTo(id)
        return .handled
    }

    /// Delete：一个直接删（同原本的垃圾桶）；好几个要确认
    private func deleteSelected() {
        let ids = Array(checked)
        guard editingTerm == nil, !ids.isEmpty else { return }
        if ids.count == 1 {
            model.deleteTerm(ids[0])
            clearSelection()
        } else {
            model.confirmDeleteTerms = ids
        }
    }

    private func clearSelection() {
        model.glossarySelection = []
        anchor = nil
    }

    /// 右键、「⋯」：在选中里而且选了好几个时是整组的菜单，不然是这一个词的
    private func menuEntries(for term: GlossaryTerm) -> [MenuEntry] {
        guard let id = term.id else { return [] }
        let selection = checked
        guard selection.count > 1, selection.contains(id) else { return termEntries(term) }
        var entries: [MenuEntry] = [.submenu(String(localized: "加到群组"), icon: "tag", groupEntries(Array(selection)))]
        if let group = groupId, let name = model.glossaryGroupName(group) {
            entries.append(.action(String(localized: "从「\(name)」移出"), icon: "minus.circle") { model.setGroup(group, terms: Array(selection), on: false) })
        }
        entries += [.divider, .action(String(localized: "删除 \(selection.count) 个…"), icon: "trash", destructive: true) { model.confirmDeleteTerms = Array(selection) }]
        return entries
    }

    /// 一个词的右键：重命名、加到群组、从这一组移出、删除
    private func termEntries(_ term: GlossaryTerm) -> [MenuEntry] {
        guard let id = term.id else { return [] }
        var entries: [MenuEntry] = [.action(String(localized: "重命名…"), icon: "pencil", shortcut: "↩") { startEditing(term) },
                                    .submenu(String(localized: "加到群组"), icon: "tag", groupEntries([id]))]
        if let group = groupId, let name = model.glossaryGroupName(group) {
            entries.append(.action(String(localized: "从「\(name)」移出"), icon: "minus.circle") { model.setGroup(group, terms: [id], on: false) })
        }
        entries += [.divider, .action(String(localized: "删除"), icon: "trash", shortcut: "⌫", destructive: true) { model.deleteTerm(id) }]
        return entries
    }

    /// 「加到群组」：每个群组（这几个词都在里面时打勾）、添加群组
    private func groupEntries(_ ids: [Int64]) -> [MenuEntry] {
        var entries: [MenuEntry] = model.glossaryGroups.map { group in
            let all = !ids.isEmpty && ids.allSatisfy { model.glossaryMemberships[$0]?.contains(group.id!) == true }
            return .toggle(group.name, isOn: all) { model.setGroup(group.id!, terms: ids, on: $0) }
        }
        if !entries.isEmpty { entries.append(.divider) }
        entries.append(.action(String(localized: "添加群组…"), icon: "plus") { groupSheet = .newGlossaryGroup(ids) })
        return entries
    }

    // MARK: 公司的词汇（R53.3）、转录提示（R124.4）

    @ViewBuilder private var company: some View {
        if !model.companyGlossary.isEmpty {
            DisclosureGroup {
                Text(model.companyGlossary.joined(separator: MeetingLanguage.ui(zh: "、", en: ", ")))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("公司的词汇（\(model.companyGlossary.count) 个）")
                    Text("由\(EnterpriseServer.shared.account?.serverName ?? String(localized: "公司"))的管理者维护，接在你的词后面一起用。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .glossaryCard()
        }
    }

    /// 转录提示的预览；放不下时说明转录会先放跟那场会议有关的词（R124.4、design §98.4）
    @ViewBuilder private var promptPreview: some View {
        let terms = CompanyGlossary.merge(model.glossary.map(\.term), model.companyGlossary)
        if !terms.isEmpty {
            let language = AppSettings.defaultMeetingLanguage
            let prompt = WhisperEngine.prompt(glossary: terms, language: language)
            let fitting = WhisperEngine.fittingTermCount(glossary: terms, language: language)
            VStack(alignment: .leading, spacing: 4) {
                if fitting < terms.count {
                    Text("共 \(terms.count) 个词，转录一次只放得下约 \(fitting) 个，会先放跟那场会议有关的词。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(String(localized: "没有相关的词时的转录提示：\(prompt)"))
                        .font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
                } else {
                    Text(String(localized: "目前的转录提示：\(prompt)"))
                        .font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 资料

    /// 选中里列在清单上的（被删掉的、筛选掉的不算，动作只作用在看得到的）
    private var checked: Set<Int64> { model.glossarySelection.intersection(shownIds) }

    /// 看着的群组；群组被删掉了当成「全部」
    private var filter: AppModel.GlossaryFilter {
        if case .group(let id) = model.glossaryFilter, model.glossaryGroupName(id) == nil { return .all }
        return model.glossaryFilter
    }

    private var groupId: Int64? { if case .group(let id) = filter { id } else { nil } }

    private func groups(of term: GlossaryTerm) -> [Int64] { model.glossaryMemberships[term.id ?? -1] ?? [] }

    private func count(_ filter: AppModel.GlossaryFilter) -> Int {
        switch filter {
        case .all: model.glossary.count
        case .ungrouped: model.glossary.count { groups(of: $0).isEmpty }
        case .group(let id): model.glossary.count { groups(of: $0).contains(id) }
        }
    }

    /// 这一组的词，照选的排序（R126.5）
    private var inFilter: [GlossaryTerm] {
        let terms: [GlossaryTerm] = switch filter {
        case .all: model.glossary
        case .ungrouped: model.glossary.filter { groups(of: $0).isEmpty }
        case .group(let id): model.glossary.filter { groups(of: $0).contains(id) }
        }
        switch sort {
        case "recent": return terms.reversed()
        case "alpha": return terms.sorted { $0.term.localizedStandardCompare($1.term) == .orderedAscending }
        default: return terms
        }
    }

    /// 目前列出来的词（框里有字时只有符合的）
    private var shown: [GlossaryTerm] {
        let q = model.glossaryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? inFilter : inFilter.filter { model.glossaryMatches($0, query: q) }
    }

    private var shownIds: [Int64] { shown.compactMap(\.id) }

    /// 每 190 pt 一栏，1～4 栏（还没量到宽度时 1 栏）
    private var columnCount: Int { max(1, min(4, Int((listWidth - 12) / 190))) }

    /// 每一栏几格（←→ 跳这么多个）
    private var rowsPerColumn: Int { max(1, (shown.count + columnCount - 1) / columnCount) }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .commaSeparatedText, .tabSeparatedText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.importGlossary(from: url, group: groupId)
    }

    /// 看着某一组时只导出那一组，文件名带群组名（R126.4）
    private func exportFile() {
        let panel = NSSavePanel()
        let name: String? = switch filter {
        case .all: nil
        case .ungrouped: String(localized: "未分类")
        case .group(let id): model.glossaryGroupName(id)
        }
        panel.nameFieldStringValue = name.map { String(localized: "拾音词汇表 - \($0).txt") } ?? String(localized: "拾音词汇表.txt")
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.exportGlossary(to: url, terms: inFilter)
    }

    private func startEditing(_ term: GlossaryTerm) {
        termText = term.term
        editingTerm = term.id
        termFocused = true
    }

    /// 改成已经有的词时合并（R100）
    private func saveTerm(_ term: GlossaryTerm) {
        let text = termText.trimmingCharacters(in: .whitespacesAndNewlines)
        editingTerm = nil
        listFocused = true
        guard let id = term.id, !text.isEmpty, text != term.term else { return }
        model.renameTerm(id, to: text)
    }
}

private extension View {
    /// 词汇页的卡片：同记录的卡片（design §101.1）
    func glossaryCard() -> some View {
        background(Color.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.cardStroke))
    }
}

/// 设置的「词汇表」页（R129.2）：只留说明、几个词和「打开词汇表」，内容在主窗口侧栏的「词汇」
struct GlossarySettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Text(GlossaryPage.description)
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        LabeledContent {
            Button("打开词汇表") { model.showGlossary() }
        } label: {
            Text(model.glossary.isEmpty ? String(localized: "还没有词汇") : String(localized: "共 \(model.glossary.count) 个词"))
            Text("词汇表在主窗口侧栏的「词汇」，可以添加、分群组、导入导出。")
        }
    }
}
