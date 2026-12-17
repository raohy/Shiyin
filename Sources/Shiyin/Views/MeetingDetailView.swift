import SwiftUI

struct MeetingDetailView: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail

    private var isRecordingThis: Bool { model.recorder.meetingId == detail.meeting.id }
    private var isTrashed: Bool { detail.meeting.deletedAt != nil }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            // 换会议时重新建立：编辑会议信息的弹窗、猜到的名字的窗口、与会者的菜单是这场的（D256）；页眉不大，重建不会慢
            MeetingTop(detail: detail, isRecording: isRecordingThis)
                .id(detail.meeting.id)
                .environment(\.textScale, 1)   // 标题列不跟着文字大小（R59.2）

            Divider()

            if isRecordingThis {
                RecordingPanel(detail: detail).id(detail.meeting.id)
            } else if detail.meeting.source == "prepared" && !isTrashed {
                PreparedMeetingView(meeting: detail.meeting)
            } else {
                // 看以前的某一版会议记录时（R115.2），记录标签页和播放条的议题带用那一版
                let shown = model.viewingNotes.map { detail.showingNotesVersion($0.notes) } ?? detail
                Group {
                    switch model.tab {
                    // 换会议时重新建立：编辑中的状态、草稿是每场会议自己的（design §21.15）；记录换会议时要先存好正在编辑的（onDisappear）
                    case .summary: NotesPage(detail: shown).id(detail.meeting.id)
                    case .transcript: TranscriptTab(detail: detail).id(detail.meeting.id)
                    case .ask: AskTab(detail: detail).id(detail.meeting.id)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // 换会议时重新建立：议题带滑过时开着的卡片是这场的
                if detail.meeting.hasAudio { PlayerBar(detail: shown).id(detail.meeting.id) }
                else if let cloud = CloudRecords.downloadingAudio(detail.meeting.id) {
                    // 录音还在从云端下载：打开时马上同步一轮（这场排最前面），下载好就换成播放条（design §117.3）
                    CloudAudioDownloading(cloud: cloud)
                        .task(id: detail.meeting.id) { await cloud.sync() }
                } else if detail.audioInCloud {
                    // 这台没有留录音（本机只留最近的录音，R152）：按「下载」再拉回来
                    CloudAudioOffloaded(meetingId: detail.meeting.id!)
                }
            }
        }
        .environment(\.meetingLanguage, detail.meeting.meetingLanguage)   // 内容的字形、标题字体（design §18.6）
        .contentTextScale()   // 会议内容的文字大小（design §38.5）
        // 提示条的「一起改…」（R163.2）：用词修正带好错误写法、正确写法
        .sheet(item: $model.replacePrefill) { prefill in
            ReplaceSheet(initialFind: prefill.find, initialReplacement: prefill.replacement)
        }
        // 文字按钮、链接用一般的字色；青瓷绿只给正在播放这类状态，各自明写（design §102.5、R128.6）
        .tint(Color.primary)
        .navigationTitle(detail.meeting.displayTitle)
        .toolbar {
            // 工具列不画玻璃胶囊、标签页是文字按钮（design §102.1、R128.1）
            if !isRecordingThis {
                if detail.meeting.source != "prepared" {
                    ToolbarItem(placement: .principal) {
                        ToolbarTabs(selection: $model.tab)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                // 垃圾桶里的会议不能操作
                if !isTrashed {
                    // 导出放在「更多」左边，看得到（R60、design §38.6）
                    if detail.meeting.source != "prepared" {
                        ToolbarItem(placement: .primaryAction) {
                            ExportMenu()
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                    ToolbarItem(placement: .primaryAction) {
                        MoreMenu(detail: detail)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            SettingsToolbarItem()
        }
    }
}

/// 页眉的信息列（design §16.3、§59）：信息和菜单放得下就排一行（中间撑开），放不下菜单换到下一行，信息用整行的宽度。
/// 原本用 ViewThatFits：每次排版都把两种摆法（里面的与会者又有四种）整个量一遍，画面上任何地方一动
/// （打字、滚动、展开笔记）页眉就跟着重量，2,000 句的会议打一个字要卡 0.2 秒（GitHub #66）。
/// 两个子 view 的理想大小、换行时信息的大小记在 cache，内容变了 SwiftUI 会叫 updateCache 才重量
struct InfoRowLayout: Layout {
    /// 同一行时信息和菜单中间至少留的宽（原本 HStack 的两段间距）、换行时两行之间
    var gap: CGFloat = 24
    var lineSpacing: CGFloat = 8

    struct Cache {
        var info: CGSize
        var menus: CGSize
        /// 换行时信息在各个宽度下的大小：与会者多、英文界面常走这条，一样不每次重量。
        /// 排版时也会用很窄的宽度问最小大小，这时与会者的 ViewThatFits 四种排法都要量过，很花时间
        var wrapped: [CGFloat: CGSize] = [:]
    }

    func makeCache(subviews: Subviews) -> Cache { measure(subviews) }

    /// 会议页每次重画（切标签页、资料重读）都会叫到：信息、菜单的理想大小没变时，换行的大小也不会变（信息列只有一行，
    /// lineLimit(1)），留着不重量（切到逐字稿一次省约 20 毫秒，2026-12-15 量到）
    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        let new = measure(subviews)
        if new.info != cache.info || new.menus != cache.menus { cache = new }
    }

    private func measure(_ subviews: Subviews) -> Cache {
        Cache(info: subviews[0].sizeThatFits(.unspecified), menus: subviews[1].sizeThatFits(.unspecified))
    }

    private func oneLine(_ width: CGFloat, _ cache: Cache) -> Bool {
        cache.info.width + gap + cache.menus.width <= width
    }

    private func wrappedInfo(_ width: CGFloat, _ subviews: Subviews, _ cache: inout Cache) -> CGSize {
        if let info = cache.wrapped[width] { return info }
        let info = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
        if cache.wrapped.count >= 8 { cache.wrapped.removeAll() }   // 拉窗口大小时不一直变多
        cache.wrapped[width] = info
        return info
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        // 没给宽度（问理想大小）时排一行
        guard let width = proposal.width, !oneLine(width, cache) else {
            return CGSize(width: proposal.width ?? cache.info.width + gap + cache.menus.width, height: max(cache.info.height, cache.menus.height))
        }
        let info = wrappedInfo(width, subviews, &cache)
        return CGSize(width: width, height: info.height + lineSpacing + cache.menus.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if oneLine(bounds.width, cache) {
            let height = max(cache.info.height, cache.menus.height)
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + (height - cache.info.height) / 2), proposal: ProposedViewSize(cache.info))
            subviews[1].place(at: CGPoint(x: bounds.maxX - cache.menus.width, y: bounds.minY + (height - cache.menus.height) / 2),
                              proposal: ProposedViewSize(cache.menus))
        } else {
            let info = wrappedInfo(bounds.width, subviews, &cache)
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: info.height))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + info.height + lineSpacing), proposal: ProposedViewSize(cache.menus))
        }
    }
}

struct MeetingHeader: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail
    @State private var editing = false

    var body: some View {
        let meeting = detail.meeting
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(meeting.displayTitle)
                    .contentTitleFont(26)
                    .textSelection(.enabled)
                    .lineLimit(2)
                // 灰色的铅笔、分享图标（design §102.2、R128.2）
                HStack(spacing: 2) {
                    QuietIconButton(systemImage: "pencil", label: String(localized: "编辑"),
                                    help: String(localized: "编辑会议信息（名称、日期、与会者…）")) { editing = true }
                        // 同其他弹窗的样子（R106、design §80）
                        .sheet(isPresented: $editing) {
                            EditInfoForm(meeting: meeting) { editing = false }
                        }
                    // 分享（R125.1）：通过企业服务器或用文件
                    QuietIconButton(systemImage: "person.badge.plus", label: String(localized: "分享"),
                                    help: String(localized: "传给同事、建立链接，或存成 .shiyin 用 AirDrop、Mail 传")) {
                        model.shareTarget = ShareTarget(meetingId: meeting.id!)
                    }
                }
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
                Spacer(minLength: 0)
            }
            // 分享的状态（D212）：打开会议页时问一次服务器；没分享过不会连网
            Color.clear.frame(height: 0).task(id: meeting.id) { if let id = meeting.id { await model.loadShareDetail(id) } }
            // 模板和语言菜单放在信息列右边，标题才能用整行的宽度（英文标题比较长，design §16.3）；
            // 信息列放不下时（说话者多、英文字比较长），菜单改到下一行，说话者名字才不会被截断（InfoRowLayout）
            InfoRowLayout {
                infoRow(meeting)
                HStack(spacing: 12) { menus(meeting) }
            }
        }
    }

    private func infoRow(_ meeting: Meeting) -> some View {
        HStack(spacing: 16) {
            if meeting.folderId != nil {
                // 子文件夹写完整路径（R153、design §128.3）
                Label(model.folderPathText(meeting.folderId), systemImage: "folder").help("这场会议所在的文件夹")
            }
            // 分享（R125.4、R125.5）：分享出去的写几个人、有没有链接（点了打开分享窗口）；导入的分享写是谁分享的
            if let share = model.shareDetails[meeting.id ?? -1] {
                Button { model.shareTarget = ShareTarget(meetingId: meeting.id!) } label: {
                    Label(share.recipients.isEmpty ? String(localized: "已建立链接")
                          : share.link == nil ? String(localized: "已分享给 \(share.recipients.count) 人")
                          : String(localized: "已分享給 \(share.recipients.count) 人・連結"), systemImage: "person.2")
                }
                .buttonStyle(.plain)
                .help("看名单、链接，或停止分享")
            }
            if let from = meeting.sharedFrom, !from.isEmpty {
                Label("来自 \(from) 的分享", systemImage: "tray.and.arrow.down")
            }
            Text("\(meeting.meetingDate) \(DateText.weekday(meeting.meetingDate))")
            if meeting.durationSeconds != nil { Text(TimeFormat.duration(meeting.durationSeconds)) }
            // 从网址导入的来源（R156.8、design §131.8）：网站名称，点了用浏览器打开
            if !meeting.sourceUrl.isEmpty, let url = URL(string: meeting.sourceUrl) {
                Button { NSWorkspace.shared.open(url) } label: {
                    Label(MediaLink.siteName(url), systemImage: "link")
                }
                .buttonStyle(.plain)
                .help(meeting.sourceUrl)
            }
            // 云端记录（design §117.5）：已同步、等着上传
            if let id = meeting.id { CloudMeetingBadge(meetingId: id) }
            if let minutes = detail.untranscribedMinutes {
                // 自动停止的录音（design §35.3、R48.3）：后面没人说话的部分没有转录
                Label("最后 \(minutes) 分钟没有人说话，没有转录", systemImage: "moon.zzz")
                    .help("录音中很久没人说话，拾音自动停止了录音。要转录全部的话，用「更多 → 重新处理 → 重新转录」。")
            }
            if !detail.speakers.isEmpty {
                // 与会者：头像加名字，最多 4 位，其他收成「+N」（design §59、R84.1）。
                // 放不下时少放几位、其他收进「+N」：不然手动改的名字会被挤到看不见（GitHub #50）。文件夹、日期这些先排，与会者用剩下的宽
                let ids = detail.speakers.keys.sorted()
                ViewThatFits(in: .horizontal) {
                    speakerChips(ids, visible: 4)
                    speakerChips(ids, visible: 3)
                    speakerChips(ids, visible: 2)
                    speakerChips(ids, visible: 1)
                }
                .layoutPriority(-1)
            } else if !meeting.participantList.isEmpty {
                Text(meeting.participantList.joined(separator: String(localized: "、")))
            }
        }
        .lineLimit(1)
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    /// 前 visible 位与会者，其他收成「+N」菜单（design §59）：每一位一个子菜单，内容同点他的名字（R84.1；GitHub #50）
    private func speakerChips(_ ids: [Int], visible: Int) -> some View {
        let more = Array(ids.dropFirst(visible))
        return HStack(spacing: 10) {
            ForEach(ids.prefix(visible), id: \.self) { idx in speakerChip(idx) }
            if !more.isEmpty {
                // 自己画的菜单（R105.5、design §79）
                FloatingMenuDropdown(name: String(localized: "其他与会者"), chevron: false, help: String(localized: "其他与会者"), entries: {
                    // 声纹自动带入的名字照样标「自动」（同外面的名字，GitHub #61）
                    more.map { idx in
                        .submenu(detail.speakers[idx] ?? "", badge: detail.speakerSources[idx] == "voiceprint" ? String(localized: "自动") : nil, nameMenu(idx))
                    }
                }) {
                    Text("+\(more.count)")
                }
            }
        }
    }

    /// 一位与会者：头像加名字。菜单按钮只画得出文字，头像放在菜单外面
    @ViewBuilder
    private func speakerChip(_ idx: Int) -> some View {
        let name = detail.speakers[idx] ?? ""
        HStack(spacing: 5) {
            PersonAvatar(name: name, color: Color.speaker(idx), size: 20, isMe: idx == detail.selfIdx, scales: false)
            if detail.speakerSources[idx] == "voiceprint" {
                AutoSpeakerName(name: name) { nameMenu(idx) }
            } else {
                // 名字是灰字，说话者的颜色只留在头像（design §102.2、R128.3）
                Button { startRenaming(idx) } label: { Text(name) }
                    .buttonStyle(.plain)
                    .help("重命名「\(name)」，整场的逐字稿和会议记录都会跟着改")
            }
        }
        // 自己画的右键菜单（R105.5）：app 层级看右键，按钮吃不掉
        .floatingContextMenu { speakerMenu(idx) }
    }

    /// 点名字的菜单：自动带入的是「是别人／不是他」（R33.4）；其他的同右键（重命名、合并到）。「+N」里的子菜单也用这份
    private func nameMenu(_ idx: Int) -> [MenuEntry] {
        guard detail.speakerSources[idx] == "voiceprint" else { return speakerMenu(idx) }
        let name = detail.speakers[idx] ?? ""
        let others = detail.speakerCandidates[idx] ?? []
        var items: [MenuEntry] = []
        if !others.isEmpty {
            items.append(.header(String(localized: "是别人：")))
            items += others.map { other in .action(other) { model.renameSpeaker(idx, to: other) } }
            items.append(.divider)
        }
        items.append(.action(String(localized: "其他人…")) { startRenaming(idx) })
        items += [.divider, .action(String(localized: "不是\(name)（不知道是谁）")) { model.rejectVoiceprintMatch(idx) }]
        return items
    }

    /// 说话者的右键（R100）：重命名、合并到别的说话者（同逐字稿）
    private func speakerMenu(_ idx: Int) -> [MenuEntry] {
        var items: [MenuEntry] = [.action(String(localized: "重命名…"), icon: "pencil") { startRenaming(idx) }]
        let others = detail.speakers.keys.sorted().filter { $0 != idx }
        if !others.isEmpty {
            items.append(.submenu(String(localized: "合并到"), icon: "person.2", others.map { other in
                .action(detail.speakers[other] ?? "") { model.mergeSpeaker(idx, into: other) }
            }))
        }
        return items
    }

    /// 重命名说话者（R160.2）：同逐字稿，主窗口打开同一个弹窗
    private func startRenaming(_ idx: Int) { model.renamingSpeaker = idx }

    /// 「会议设置」：模板、会议语言、大约几个人放在一起（design §59、R84.2）；文件菜单照旧
    @ViewBuilder
    private func menus(_ meeting: Meeting) -> some View {
        let template = model.templates.first { $0.id == meeting.templateId }?.displayName ?? String(localized: "一般会议")
        let recordingThis = model.recorder.isRecording && model.recorder.meetingId == meeting.id
        // 自己画的菜单（R105.5、design §79）：没有框，跟信息列同一层，不比标题抢眼（design §59）；灰字（design §102.2）
        FloatingMenuDropdown(recordingThis && meeting.minSpeakers != nil
                             ? String(localized: "\(template)・\(meeting.meetingLanguage.name)・大約 \(meeting.minSpeakers ?? 0) 人")
                             : String(localized: "\(template)・\(meeting.meetingLanguage.name)"),
                             systemImage: "slider.horizontal.3",
                             help: recordingThis
                                ? String(localized: "模板、会议语言、大约几个人。人多、吵杂或手机放在桌上录音时，先告诉拾音大约几个人，说话者会分得比较准")
                                : String(localized: "模板和会议语言。换了之后，从「更多 → 重新处理」重新转录或刷新会议记录")) {
            var items: [MenuEntry] = [.header(String(localized: "模板"))]
            items += MenuEntry.choices(model.templates.map { ($0.id, $0.displayName) }, selected: meeting.templateId) { model.setTemplate($0) }
            // 会议语言（design §16.3）
            items += [.divider, .header(String(localized: "会议语言"))]
            items += MenuEntry.choices(MeetingLanguage.allCases.map { ($0, $0.name) }, selected: meeting.meetingLanguage) { model.setMeetingLanguage($0) }
            // 录音中先填人数（design §26.2）：录完转录时用。十几个选项放子菜单，菜单才不会比屏幕高
            if recordingThis {
                let counts: [(value: Int?, title: String)] = [(nil, String(localized: "自动判断"))]
                    + (2...12).map { (n: Int) -> (value: Int?, title: String) in (n, String(localized: "\(n) 人")) }
                items += [.divider, .submenu(String(localized: "大约几个人"), icon: "person.3",
                                             MenuEntry.choices(counts, selected: meeting.minSpeakers) { model.setMinSpeakers($0) })]
            } else if meeting.deletedAt == nil {
                // 录完才发现人数不对（R22.5、GitHub #57）：同一个地方打开重新识别说话者，在那里选大约几个人
                items += [.divider, .action(String(localized: "大约几个人…"), icon: "person.3") { model.requestRediarize() }]
            }
            return items
        }
        .foregroundStyle(.secondary)
        // 会议的参考文件（design §39.4）：垃圾桶里的会议不放
        if meeting.deletedAt == nil { DocumentsMenu(detail: detail).foregroundStyle(.secondary) }
    }
}

/// 工具列中间的标签页（design §102.1、R128.1）：文字按钮，选到的有淡灰底、字照常的颜色，不用分段控制和强调色
struct ToolbarTabs: View {
    @Binding var selection: DetailTab
    @State private var hovered: DetailTab?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(DetailTab.allCases) { tab in
                let selected = tab == selection
                Button { selection = tab } label: {
                    Text(tab.label)
                        .font(.system(size: 13))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background(selected ? Color.primary.opacity(0.09) : hovered == tab ? Color.primary.opacity(0.05) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? tab : (hovered == tab ? nil : hovered) }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("标签页"))
    }
}

/// 修改标题、日期、与会者
struct EditInfoForm: View {
    @Environment(AppModel.self) private var model
    let meeting: Meeting
    let onDone: () -> Void
    @State private var title = ""
    @State private var date = Date()
    @State private var participants = ""
    /// 与会者栏打开时预先填的（GitHub #50）：存起来比对，弹窗开着时说话者改了名字也不会被当成用户改过
    @State private var prefilled = ""

    var body: some View {
        let edited = title.trimmingCharacters(in: .whitespaces)
        // 没改就不能按（R160.5）；标题清空是交给整理时取名（同导入的「选填」），可以存
        let changed = edited != meeting.displayTitle || DateText.string(date) != meeting.meetingDate || participants != prefilled
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(title: String(localized: "编辑会议信息"),
                        subtitle: edited.isEmpty ? String(localized: "标题空白时，整理会议记录时会自动取名。") : String(localized: "标题、日期、与会者。"),
                        onClose: onDone)
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "标题"))
                SheetTextField(placeholder: String(localized: "标题"), text: $title, focusOnAppear: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "会议日期"))
                SheetDateField(label: String(localized: "会议日期"), date: $date)
            }
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "与会者"))
                SheetTextField(placeholder: String(localized: "用逗号分隔"), text: $participants)
            }
            // 从网址导入的来源（R156.8）：点了用浏览器打开
            if let url = URL(string: meeting.sourceUrl), !meeting.sourceUrl.isEmpty {
                HStack(spacing: 4) {
                    Text("来源：").foregroundStyle(.secondary)
                    Link(MediaLink.siteName(url), destination: url)
                        .help(meeting.sourceUrl)
                }
                .font(.callout)
            }
            HStack(spacing: 10) {
                Spacer()
                Button("取消", action: onDone)
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    // 标题栏预先填的是显示用的标题（还没命名时是文件名）；没动过就照原样存，不然会被当成自订标题锁住，整理时不会再取名。
                    // 与会者一样：预先带入的说话者没动过就不写进去（说话者之后改名，这里才不会留着旧名字）
                    model.updateInfo(title: edited == meeting.displayTitle ? meeting.title : edited,
                                     date: DateText.string(date), participants: participants == prefilled ? meeting.participants : participants)
                    onDone()
                }
                .buttonStyle(SheetPillButtonStyle(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!changed)
                .help(changed ? "" : String(localized: "还没有修改"))
            }
        }
        .sheetChrome()
        .onAppear {
            title = meeting.displayTitle
            date = DateText.date(meeting.meetingDate) ?? Date()
            // 原本填的加上会议页上方的说话者
            let names = (model.detail?.meeting.id == meeting.id ? model.detail?.speakers : nil)?.sorted { $0.key < $1.key }.map(\.value) ?? []
            prefilled = meeting.participantsWithSpeakers(names, separator: String(localized: "、"))
            participants = prefilled
        }
    }
}

struct TrashBanner: View {
    @Environment(AppModel.self) private var model
    let meetingId: Int64

    var body: some View {
        HStack(spacing: 12) {
            Label("这场会议在垃圾桶里，30 天后会永久删除", systemImage: "trash")
            Spacer()
            Button("还原") { model.restore(meetingId) }
            Button("永久删除…", role: .destructive) { model.confirmPurge = [meetingId] }   // 会开确认（R160.8）
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// 录音快被公司规定删掉（R142.3、design §114.3）：灰色的提示条，「导出录音…」打开导出窗口、选好录音
struct RetentionBanner: View {
    @Environment(AppModel.self) private var model
    let daysLeft: Int

    var body: some View {
        HStack(spacing: 12) {
            Label(daysLeft == 0 ? String(localized: "录音今天会依公司规定删除，逐字稿和会议记录会留着。")
                                : String(localized: "录音会在 \(daysLeft) 天后依公司规定删除，逐字稿和会议记录会留着。"),
                  systemImage: "info.circle")
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("导出录音…") {
                model.exportInitialItem = .audio
                model.openExportSheet()
            }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// 工作进度、失败原因
struct StatusBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let detail: MeetingDetail

    var body: some View {
        if model.applyingEdit == detail.meeting.id {
            // 编辑会议、分成两场、还原：接录音要几秒（design §81.5）
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在套用编辑…")
                Spacer(minLength: 12)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        } else if let status = model.detailStatus, status != .recording, let content = content(status) {
            HStack(spacing: 12) {
                content
                Spacer(minLength: 12)
                actions(status)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(background(status), in: RoundedRectangle(cornerRadius: 8))
        } else if let helper = model.runner.running.values.first(where: {
            $0.job.meetingId == detail.meeting.id && ($0.job.kind == .correct || $0.job.kind == .nameSpeakers || $0.job.kind == .rediarize)
        }) {
            // 背景的辅助工作（design §21.2）：不算会议的状态，但让用户知道还在跑
            let provider = helper.provider?.shortLabel ?? ""
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                switch helper.job.kind {
                case .correct: Text("正在用 \(provider) 检查可能听错的字…")
                case .rediarize: Text("正在重新识别说话者…")
                default: Text("正在用 \(provider) 猜说话者的名字…")
                }
                Spacer(minLength: 12)
                Button("取消") { model.cancelJobs() }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        } else if let result = model.helperResult, result.meetingId == detail.meeting.id {
            // 做完的结果留在同一个位置（GitHub #67），按「知道了」收起
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                Text(result.text)
                Spacer(minLength: 12)
                Button("知道了") { model.helperResult = nil }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func content(_ status: MeetingStatus) -> AnyView? {
        let running = model.runner.runningJob(for: detail.meeting.id!)
        switch status {
        case .queued:
            if detail.latestJob?.kind == .download { return AnyView(Label("排队等待下载", systemImage: "clock")) }
            guard detail.latestJob?.kind == .transcribe else { return AnyView(Label("排队等待整理", systemImage: "clock")) }
            // 排第几（R122.3、design §96.3）：不算正在转的那场
            switch model.queuePosition(detail.meeting.id!) {
            case 0?: return AnyView(Label("排队等待转录，下一个就轮到这场", systemImage: "clock"))
            case let ahead?: return AnyView(Label("排队等待转录，前面还有 \(ahead) 场在排队", systemImage: "clock"))
            case nil: return AnyView(Label("排队等待转录", systemImage: "clock"))
            }
        case .transcribing(_, _) where running?.server?.waiting == true:
            // 在等企业服务器（连不上、登录失效，R50.5）：不显示百分比
            return AnyView(Label(running?.server?.text ?? "", systemImage: "clock").lineLimit(2))
        case .transcribing(_, let stage) where running?.server?.queued == true:
            // 在服务器上排队：进度不会动，不显示百分比、剩余时间（同上面的排队等待转录）
            let note = running?.server?.text ?? ""
            return AnyView(Label(String(localized: "\(stage)中") + (note.isEmpty ? "" : String(localized: "，\(note)")), systemImage: "clock").lineLimit(2))
        case .transcribing(let progress, let stage):
            let note = running?.server?.text ?? ""
            return AnyView(HStack(spacing: 10) {
                Text(transcribingText(progress, stage: stage, remaining: running?.remaining) + (note.isEmpty ? "" : String(localized: "，\(note)")))
                    .monospacedDigit()
                if let progress {
                    ProgressView(value: progress).frame(width: 160).tint(.signal)
                } else {
                    ProgressView().controlSize(.small)
                }
            })
        case .summarizing:
            let provider = running?.provider?.shortLabel ?? ""
            return AnyView(HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                switch running?.job.kind {
                case .revise: Text("正在用 \(provider) 依你的回答修正会议记录…")
                default: Text("正在用 \(provider) 整理会议记录…")
                }
            })
        case .failed(let kind, let stored):
            let message = MeetingLanguage.uiStored(stored)
            return AnyView(Label {
                Text(kind == .transcribe ? String(localized: "转录失败：\(message)")
                     : kind == .download ? String(localized: "下载失败：\(message)") : String(localized: "整理失败：\(message)"))
                    .lineLimit(3).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            })
        case .cancelled:
            return AnyView(Label(detail.latestJob?.kind == .download ? String(localized: "已取消下载") : String(localized: "已取消转录"),
                                 systemImage: "xmark.circle"))
        default:
            return nil
        }
    }

    @ViewBuilder
    private func actions(_ status: MeetingStatus) -> some View {
        switch status {
        case .transcribing where model.runner.runningJob(for: detail.meeting.id!)?.server != nil:
            // 企业服务器在排队、连不上时，可以改在这台 Mac 转录（R50.5）
            Button("改在这台电脑转录") { model.runner.transcribeLocally(meetingId: detail.meeting.id!) }
            // 云端的额度用完（R136.7）
            if model.runner.runningJob(for: detail.meeting.id!)?.server?.quota == true { Button("升级方案…") { model.openCloudPricing() } }
            Button("取消") { model.cancelJobs() }
        case .queued where (model.queuePosition(detail.meeting.id!) ?? 0) > 0:
            // 先转录这场（R122.3、design §96.3）：已经是下一个时不放
            Button("先转录这场") { model.prioritizeTranscription([detail.meeting.id!], announce: false) }
            Button("取消") { model.cancelJobs() }
        case .queued, .transcribing, .summarizing: Button("取消") { model.cancelJobs() }
        case .failed(.download, _):
            // 从网址导入的下载（R156.7）：同一个网址再排一次
            Button("重新下载") { model.retry() }
        case .failed(let kind, let message):
            // 设置问题（没登录、key 错误…）而且还没修好（R46.2、design §34.4）：给修的按钮，不放「重试」（重试也一样会失败）
            if kind != .transcribe, LLMError.isSetupProblem(errorKind: detail.latestJob?.errorKind),
               let problem = model.summarizerProblem {
                Button(problem.actionTitle) {
                    switch problem.action {
                    case .openSettings: openWindow.settings(problem.settingsPage)
                    case .login(let provider): CLILogin.openLogin(provider)
                    }
                }
            } else {
                // 登录问题（3.1.2）：先引导重新登录，登录完再按重试
                if kind != .transcribe, LLMError.isLoginMessage(message),
                   AppSettings.provider.isCLI {
                    // 桌面版附的 codex：打开那个 app 登录（R55.3）
                    let title = CLILogin.desktopApp(AppSettings.provider).map { String(localized: "打开 \($0) 登录") }
                        ?? String(localized: "重新登录 \(AppSettings.provider.shortLabel)")
                    Button(title) { CLILogin.openLogin(AppSettings.provider) }
                }
                // 云端的整理次数用完（R136.7）
                if kind != .transcribe, detail.latestJob?.errorKind == "LLMError.quota" { Button("升级方案…") { model.openCloudPricing() } }
                // 比云端方案的单场上限长（R136.7）：改在这台电脑转，或升级后重试
                if kind == .transcribe, detail.latestJob?.errorKind == "ServerTranscriber.tooLong" {
                    Button("改在这台电脑转录") { model.retryLocally() }
                    Button("升级方案…") { model.openCloudPricing() }
                }
                Button("重试") { model.retry() }
            }
        case .cancelled: Button(detail.latestJob?.kind == .download ? String(localized: "重新下载") : String(localized: "重新转录")) { model.retry() }
        default: EmptyView()
        }
    }

    private func background(_ status: MeetingStatus) -> Color {
        if case .failed = status { return Color.red.opacity(0.1) }
        return Color.signal.opacity(0.12)
    }

    private func transcribingText(_ progress: Double?, stage: String, remaining: TimeInterval?) -> String {
        guard let progress else { return stage.isEmpty ? String(localized: "准备转录…") : "\(stage)…" }
        var text = String(localized: "\(stage.isEmpty ? String(localized: "转录") : stage)中 \(Int(progress * 100))%")
        if let remaining, remaining > 0 {
            text += remaining < 60 ? String(localized: "，快好了") : String(localized: "，约剩 \(Int((remaining / 60).rounded(.up))) 分钟")
        }
        return text
    }
}

/// 右上角的「导出」（R60、design §38.6）：按下打开导出对话框，箭头直接复制会议记录。
/// 按钮和箭头分成两个控制项，各自有辅助功能的名字（A11Y1：分割菜单的箭头在 VoiceOver 没有名字）。
/// 工具列的菜单建立一次就不更新，动作在按下时才看目前选中的会议（同「更多」）
struct ExportMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ControlGroup {
            Button { model.openExportSheet() } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .labelStyle(.titleAndIcon)
            .help("导出会议记录、逐字稿或录音（⌘E）；箭头可以直接复制会议记录")
            Menu {
                Button("复制会议记录：保留格式（贴到 Word、Notion、邮件）") { model.copyNotes(.rich) }
                Button("复制会议记录：Markdown") { model.copyNotes(.markdown) }
                Button("复制会议记录：纯文字（贴到 Slack、消息）") { model.copyNotes(.plain) }
                Divider()
                Button("复制心智图（图片）") { model.copyMindMap() }
            } label: {
                Label("复制", systemImage: "chevron.down")
            }
            .menuIndicator(.hidden)
            .help("复制会议记录或心智图")
            .accessibilityLabel(Text("复制"))
        }
        .controlGroupStyle(.navigation)
    }
}

struct MoreMenu: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail

    // 工具列右上角的菜单创建一次就不会更新（换会议、工作开始或结束都一样，加 .id 也没用），
    // 所以这里不预先禁用：按下时由 AppModel 检查目前的会议，不能做就说明原因
    var body: some View {
        // 三项（R44.4、R60，design §33.2、§38.6）：重新处理的四个动作收成子菜单；两个「复原」回到记录的编辑列和说话者的改名处；
        // 导出、复制会议记录在左边的「导出」
        Menu {
            Menu("重新处理", systemImage: "arrow.clockwise") {
                Button("刷新会议记录", systemImage: "arrow.clockwise") { model.resummarize() }
                Button("检查可能听错的字", systemImage: "text.magnifyingglass") { model.checkTranscript() }
                Button("再找不确定的地方", systemImage: "questionmark.bubble") { model.findMoreReview() }
                Button("重新转录（含说话者识别）", systemImage: "waveform") { model.retranscribe() }
                Button("重新识别说话者…", systemImage: "person.2.wave.2") { model.requestRediarize() }
            }
            // 编辑会议（R107.1）。菜单建立一次就不更新，「还原」一直在，没编辑过时按了说明（R107.8）
            Button("编辑会议…", systemImage: "scissors") { if let id = model.selection { model.requestEditMeeting(id) } }
            Button("还原成编辑前的样子…", systemImage: "arrow.uturn.backward") { if let id = model.selection { model.requestRestoreEdit(id) } }
            Divider()
            // 工具列的菜单创建一次就不会更新（禁用状态、按钮记住的会议），动作一律在按下时才看目前选中的会议
            FolderMenu()
            DestructiveMenuButton(String(localized: "移到垃圾桶")) {
                if let id = model.selection { model.moveToTrash(id) }
            }
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }
        // 工具列的菜单只显示图标，辅助功能拿不到 Label 的文字，要另外给名字
        .accessibilityLabel(Text("更多"))
        .help("更多动作")
    }
}

/// 会议页上方：标题、状态或垃圾桶提示、草稿提示。截屏（DEBUG 的 snapshot）也用这一份
struct MeetingTop: View {
    let detail: MeetingDetail
    var isRecording = false

    var body: some View {
        let trashed = detail.meeting.deletedAt != nil
        VStack(alignment: .leading, spacing: 14) {
            MeetingHeader(detail: detail)
            if trashed { TrashBanner(meetingId: detail.meeting.id!) } else { StatusBanner(detail: detail) }
            // 公司规定的录音保留（R142.3）：3 天内会被删时提醒，可以先导出
            if !trashed, !isRecording, detail.meeting.hasAudio,
               let left = CompanyPolicy.audioDaysLeft(detail.meeting, policy: CompanyPolicy.account?.deviceRetention), left <= 3 {
                RetentionBanner(daysLeft: left)
            }
            if detail.meeting.notesDraft != 0 && detail.notes != nil && !isRecording && !trashed {
                DraftNotesBanner()
            }
            if !detail.speakerSuggestions.isEmpty && !isRecording && !trashed {
                SpeakerSuggestionsBanner(detail: detail)
            }
            if !isRecording && !trashed { TermFixBanner(meetingId: detail.meeting.id!) }
        }
        .padding(.horizontal, 32)
        .padding(.top, 22)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 会议记录是用实时逐字稿整理的草稿（design §21.3、R19.1）
struct DraftNotesBanner: View {
    var body: some View {
        Label("草稿：用录音中的实时逐字稿整理的，正式转录完成后会自动更新", systemImage: "doc.badge.clock")
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// 声纹自动带入的说话者名字（design §21.4、R19.3）：名字后面标「自动」。
/// 点一下直接选是别人（最像的几位认识的人，一次改名、记住声音、改会议记录，R33.4），或说不是他（菜单是 `MeetingHeader.nameMenu`）
private struct AutoSpeakerName: View {
    let name: String
    let entries: () -> [MenuEntry]

    var body: some View {
        HStack(spacing: 3) {
            // 自己画的菜单（R105.5、design §79）
            FloatingMenuDropdown(name: name, chevron: false, entries: entries) {
                Text(name)
            }
            .foregroundStyle(.secondary)   // 名字是灰字，颜色只在头像（R128.3）
            .padding(.horizontal, -6).padding(.vertical, -3)   // 抵掉按钮的内距：名字跟其他与会者对齐，滑过的底照样有
            Text("自动")
                .font(.caption2)
                .fixedSize()   // 信息列挤的时候不能被压成半个字
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.15), in: Capsule())
        }
        .help("拾音认出这个人的声音，自动带入名字。不对的话点名字")
    }
}

/// 在记录、标题改字之后，建议一起改逐字稿（R163、design §137）：「一起改…」打开带好字的用词修正，✕ 收起来。
/// 同猜到说话者那一条的样子
struct TermFixBanner: View {
    @Environment(AppModel.self) private var model
    let meetingId: Int64

    var body: some View {
        if let fix = model.termFix, fix.meetingId == meetingId {
            HStack(spacing: 10) {
                Label(String(localized: "逐字稿还有 \(fix.offer.segments) 段写成「\(fix.offer.from)」，要一起改成「\(fix.offer.to)」吗？"),
                      systemImage: "character.cursor.ibeam")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button("一起改…") { model.openTermFix() }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .help(String(localized: "打开用词修正，把「\(fix.offer.from)」换成「\(fix.offer.to)」"))
                QuietIconButton(systemImage: "xmark", label: String(localized: "不用"), size: 11) { model.termFix = nil }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.celadon.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// AI 猜到的说话者名字（design §21.5、R19.2）：按「套用」才改名
private struct SpeakerSuggestionsBanner: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail
    @State private var showing = false

    var body: some View {
        let suggestions = detail.speakerSuggestions.sorted { $0.key < $1.key }
        HStack(spacing: 10) {
            Label("猜到 \(suggestions.count) 位说话者的名字", systemImage: "person.crop.circle.badge.questionmark")
            Spacer()
            Button("查看") { showing = true }
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("猜到的说话者名字").font(.title3).fontWeight(.bold)
                        ForEach(suggestions, id: \.key) { idx, suggestion in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Text(detail.speakers[idx] ?? "").foregroundStyle(Color.speaker(idx))
                                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                                    Text(suggestion.name).fontWeight(.semibold)
                                    Spacer()
                                    Button("忽略") { model.dismissSpeakerSuggestion(idx) }.buttonStyle(.link)
                                    Button("套用") { model.applySpeakerSuggestion(idx) }.buttonStyle(.link)
                                }
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    if !suggestion.time.isEmpty { TimeButton(time: suggestion.time) }
                                    Text(suggestion.reason).font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Divider()
                        HStack {
                            Text("套用后，逐字稿和会议记录都会换成名字。").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("全部套用") { model.applyAllSpeakerSuggestions(); showing = false }
                                .buttonStyle(SheetPillButtonStyle(.primary, compact: true))
                        }
                    }
                    .padding(18)
                    .frame(width: 420)
                }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.celadon.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}
