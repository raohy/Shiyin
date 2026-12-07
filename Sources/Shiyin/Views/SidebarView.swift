import SwiftUI
import UniformTypeIdentifiers

// 侧栏：会议清单、文件夹、人物、词汇的入口（从 MainWindow.swift 分出来，2026-12-01）

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var trashTargeted = false

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            let searching = !model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty
            if searching {
                SearchResultsList()
            } else if model.sidebarMode == .people && !model.showTrash {
                peopleList
            } else {
                meetingList
            }
            Divider()
            if model.importingCount > 0 {
                // 大文件在背景导入（design §21.13、R20.4）
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在导入 \(model.importingCount) 个文件…").foregroundStyle(.secondary)
                    Spacer()
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.top, 8)
            }
            // 云端记录的同步状态（design §117.5）：同步中、失败、空间满了才出现
            CloudSyncStatus()
            HStack {
                Button {
                    model.showTrash.toggle()
                    model.selection = nil
                } label: {
                    Label(model.showTrash ? "回到所有会议" : "垃圾桶（\(model.trash.count)）",
                          systemImage: model.showTrash ? "chevron.backward" : "trash")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(trashTargeted ? Color.celadon : .secondary)
                // 会议拖到这里＝移到垃圾桶（R103.1，可以还原）
                .meetingDrop(enabled: !model.showTrash, targeted: $trashTargeted) { model.moveToTrash($0) }
                Spacer()
                // 导入放这里：侧边栏的工具列放不下，会被收进「>>」（design §22.2、R21.5）；垃圾桶里换成清空（R88.3）
                if model.showTrash {
                    Button { model.confirmEmptyTrash = true } label: {
                        Label("清空垃圾桶…", systemImage: "trash.slash")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(model.trash.isEmpty)
                } else {
                    // 点字＝导入文件；旁边的箭头是自己画的菜单，还有「从链接导入…」（R135、R105.5）
                    HStack(spacing: 0) {
                        Button { model.showFileImporter = true } label: {
                            Label("导入", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderless)
                        FloatingMenuDropdown(name: String(localized: "更多导入方式"), entries: {
                            [.action(String(localized: "导入录音或文件…"), icon: "square.and.arrow.down", shortcut: "⌘O") { model.showFileImporter = true },
                             .action(String(localized: "从链接导入…"), icon: "link", shortcut: "⇧⌘O") { model.showLinkImport() }]
                            // iCloud 同步（R147.7）：没打开时打开设置，打开了马上同步一次；没有 iCloud 权限的版本没有这一项（R147.1）
                            + (ICloudSync.supported ? [.action(String(localized: "iCloud 同步"), icon: "icloud") { model.syncICloudNow() }] : [])
                        }) { EmptyView() }
                    }
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .help("导入录音、视频、逐字稿或 .shiyin 封包（⌘O）；箭头里可以粘贴分享的网址（⇧⌘O）")
                }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .searchable(text: $model.searchQuery, placement: .sidebar, prompt: "搜索所有会议")
        .onAppear { model.reloadPeopleOverview() }
        .toolbar {
            ToolbarItemGroup {
                RecordingControls()
                // 问所有会议（design §21.8）；录音中放不下，会被收进「>>」（design §22.2）
                if !model.recorder.isRecording {
                    Button { model.openPreparation() } label: {
                        Label("准备会议", systemImage: "square.and.pencil")
                    }
                    Button { model.openWindowById?("ask") } label: {
                        Label("提问", systemImage: "questionmark.bubble")
                    }
                    .help("问所有会议，回答附上是哪一场会议、哪个时间点")
                }
            }
            .sharedBackgroundVisibility(.hidden)   // 不画玻璃胶囊（design §102.1）
        }
    }

    /// 侧栏最上面的两组（design §60.2、R85.1）：所有会议、人物，再来是文件夹。跟文件夹同一种列，
    /// 点了换下面那一段的内容（macOS 的侧栏是导览清单，不放分段控制）
    @ViewBuilder
    private var scopeSections: some View {
        let people = model.sidebarMode == .people
        Section {
            // 所有会议是回到默认的画面，不画选到的样子；人物模式时人物亮
            FolderRow(name: String(localized: "所有会议"), count: model.meetings.count, symbol: "tray.full", selected: false) {
                model.sidebarMode = .meetings
                model.folderFilter = nil
            }
            FolderRow(name: String(localized: "人物"), count: model.peopleOverview.count, symbol: "person.2", selected: people) {
                model.sidebarMode = .people
                model.reloadPeopleOverview()
            }
            // 词汇表（R129、design §103）：下面的列表照旧是会议
            FolderRow(name: MeetingLanguage.ui(zh: "词汇", en: "Glossary"), count: model.glossary.count, symbol: "character.book.closed",
                      selected: model.sidebarMode == .glossary, countLabel: String(localized: "\(model.glossary.count) 个词")) {
                model.sidebarMode = .glossary
            }
        }
        // 段落可以收起；每个文件夹可以在原地展开最近的会议（R101、design §75）。一直显示，标题右边「+」建空的文件夹（R104、design §78）
        Section {
            if model.isSectionExpanded("folders") {
                SidebarFolderRows()
                if model.folders.isEmpty {
                    Text("按 + 添加文件夹").font(.callout).foregroundStyle(.secondary).selectionDisabled()
                }
            }
        } header: {
            HStack(spacing: 6) {
                // 段落标题跟「+」在辅助功能里并成一个组件，按下去要是「+」，收合改成有名字的动作（同会议列表的标题）
                SidebarSectionHeader(title: String(localized: "文件夹"), key: "folders", besideMenu: true)
                Spacer(minLength: 4)
                // 不用 Button：List 里的 SwiftUI 按钮会让整个表格的点击卡住（见 sidebarClick）
                SidebarHeaderIcon(systemName: "plus")
                    .sidebarClick { model.renameTarget = .newFolder([]) }
                    .padding(.trailing, SidebarHeaderIcon.trailing)
                    .help("新文件夹")
                    .accessibilityElement()
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(Text("新文件夹"))
                    .accessibilityAction { model.renameTarget = .newFolder([]) }
            }
        }
        // 与我分享（R125.5、design §99.4）：有东西时才出现
        if !model.sharedWithMe.isEmpty {
            Section {
                if model.isSectionExpanded("shared") {
                    ForEach(model.sharedWithMe) { item in
                        let selected = model.selection == nil && model.selectedShared == item.id
                        SharedRow(item: item)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .sidebarClick { model.selectShared(item.id) }
                            .floatingRowMenu(selected: selected) { model.sharedMenu(item) }
                            .sidebarSelectableRow(selected: selected)
                    }
                }
            } header: {
                SidebarSectionHeader(title: String(localized: "与我分享"), key: "shared")
            }
        }
    }

    /// 一场会议的列：右边的「⋯」跟右键同一份（R100）；选到的是多选里的一场时，菜单对整个多选
    private func meetingRow(_ row: MeetingRow) -> some View {
        let selected = model.listSelection.contains(row.id)
        return MeetingRowView(row: row, status: model.status(row))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // 拖到文件夹、其他会议的标题、垃圾桶（R103.1）；在多选里时拖整个多选。点一下选中（⌘、⇧ 多选）也在这里，
            // 不经过 List 自己的点击、拖动（design §77）。垃圾桶里的不能拖。把手只盖内容，不盖右边的「⋯」
            .sidebarDragHandle(type: model.showTrash ? nil : .shiyinMeetingIDs, label: row.meeting.displayTitle,
                               data: { Data(model.dragIDs(for: row.id).map(String.init).joined(separator: ",").utf8) }) {
                model.clickMeetingRow(row.id, modifiers: $0)
            }
            // 「⋯」和右键：自己画的菜单（R105）；选到的是多选里的一场时，菜单对整个多选
            .floatingRowMenu(selected: selected) { model.meetingMenu(model.dragIDs(for: row.id)) }
            .sidebarSelectableRow(selected: selected)
            .tag(row.id)
    }

    /// 人物模式：上面同样是所有会议、人物、文件夹，下面是认识的人（design §60.2）
    private var peopleList: some View {
        @Bindable var model = model
        return List(selection: $model.selectedPerson) {
            scopeSections
            Section {
                if model.isSectionExpanded("people") {
                    ForEach(model.peopleOverview) { person in
                        PersonRow(person: person)
                            .floatingRowMenu(selected: model.selectedPerson == person.id) { model.personMenu(person) }
                            .sidebarSelectableRow(selected: model.selectedPerson == person.id)
                            .tag(person.id)
                    }
                    if model.peopleOverview.isEmpty {
                        Text("在逐字稿点「说话者 1」改成名字，或到设置录一段你自己的声音，拾音就会记住这个人。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .selectionDisabled()
                    }
                }
            } header: {
                SidebarSectionHeader(title: String(localized: "人物"), key: "people")
            }
        }
        // 选到一个人时按 Return 重命名、Delete 移除（R85.7、R100）
        .onKeyPress(.return) { model.sidebarReturn() ? .handled : .ignored }
        .onDeleteCommand { model.sidebarDelete() }
    }

    private var meetingList: some View {
        @Bindable var model = model
        // 多选（R88、design §62）：⌘、⇧ 点击；右键在选中的列上是全部
        return List(selection: $model.listSelection) {
            if model.showTrash {
                Text("垃圾桶里的会议 30 天后会永久删除").font(.caption).foregroundStyle(.secondary)
            } else {
                scopeSections
            }
            if model.showTrash {
                Section {
                    ForEach(model.filteredMeetings) { row in meetingRow(row) }
                }
            } else {
                // 排序、分组、筛选（R97、design §71）：标题那一列有「显示方式」，分组时每组一段
                // 会议列表、分组的每一组都可以收起（R101、design §75）
                let groups = model.meetingGroups
                let grouped = model.effectiveGrouping != .none
                let expanded = model.isSectionExpanded("meetings")
                Section {
                    if expanded {
                        // 看著共用資料夾：最上面一行「還有 N 場是同事放的・在網頁上看」（R151.3）
                        if let folder = model.folderFilter, model.folderRecord(folder)?.sharedOthers ?? 0 > 0 {
                            SharedOthersLine(folderId: folder).selectionDisabled()
                        }
                        if model.meetingFilter.isActive { MeetingFilterBar() }
                        if model.meetingFilter.isActive && model.filteredMeetings.isEmpty { MeetingFilterEmpty() }
                        if model.listShowsOthersOnly && model.filteredMeetings.isEmpty {
                            Text("不在文件夹里的会议会列在这里").font(.callout).foregroundStyle(.secondary).selectionDisabled()
                        }
                        if !grouped, let rows = groups.first?.rows {
                            ForEach(rows) { row in meetingRow(row) }
                        }
                    }
                } header: {
                    MeetingListHeader()
                }
                if grouped && expanded {
                    ForEach(groups) { group in
                        let key = AppModel.groupKey(group)
                        Section {
                            if model.isSectionExpanded(key) {
                                ForEach(group.rows) { row in meetingRow(row) }
                            }
                        } header: {
                            SidebarSectionHeader(title: group.title, key: key)
                        }
                    }
                }
            }
        }
        // 键盘（R100）：Return 重命名、Delete 移到垃圾桶（垃圾桶里是永久删除），都照现在选到的
        .onKeyPress(.return) { model.sidebarReturn() ? .handled : .ignored }
        .onDeleteCommand { model.sidebarDelete() }
        .overlay {
            if model.filteredMeetings.isEmpty && model.showTrash {
                Text("垃圾桶是空的").foregroundStyle(.secondary)
            }
        }
    }
}
