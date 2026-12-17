import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    var body: some View {
        @Bindable var model = model
        MainView()
            .tint(.celadon)
            .onAppear {
                let open = openWindow
                model.openMainWindow = {
                    open(id: "main")
                    NSApp.activate()
                }
                model.openWindowById = { open(id: $0) }
                // 第一次使用：打开引导（R10.2）
                if !hasCompletedOnboarding { openWindow(id: "onboarding") }
                model.promptAccountIfNeeded()
            }
            // 录音中不跳账号的弹窗（R136.4），录完再跳
            .onChange(of: model.recorder.isRecording) { _, recording in if !recording { model.promptAccountIfNeeded() } }
            .fileImporter(isPresented: $model.showFileImporter,
                          allowedContentTypes: Importer.contentTypes + Importer.otherTypes,
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { model.requestImport(urls) }
            }
            .sheet(isPresented: $model.showImportSheet) { ImportSheet(urls: model.pendingImport) }
            .sheet(isPresented: $model.showExportSheet) { ExportSheet() }
            .sheet(item: $model.shareTarget) { ShareSheet(meetingId: $0.meetingId, startWithEmail: $0.email) }
            .sheet(item: $model.linkImport, onDismiss: { model.linkImport = nil }) { ImportLinkSheet(state: $0) }
            .sheet(isPresented: $model.showAccountSheet) { AccountSheet() }
            .sheet(isPresented: $model.showRediarizeSheet) { RediarizeSheet() }
            .sheet(isPresented: $model.showPreparationSheet) { MeetingPreparationEditor(meetingId: model.preparationMeetingId) }
            .sheet(isPresented: $model.showStopTimerSheet) { StopTimerSheet() }
            // 错误、麦克风权限、录音的提醒（R160.1、design §135.1）：拾音样式的弹窗，叠在最上层的弹窗上（导出、分享开着时也看得到）。
            // initial：主窗口关着时发生的，打开时才出现（同原本的警告框）
            .onChange(of: model.errorMessage, initial: true) { _, message in
                guard let message else { return AppDialog.dismiss("error") }
                AppDialog.presentOnMain(ConfirmRequest(id: "error", title: String(localized: "出了一点问题"), message: message,
                                                 confirmTitle: String(localized: "好"), destructive: false, cancelTitle: nil) {
                    if model.errorMessage == message { model.errorMessage = nil }
                })
            }
            .onChange(of: model.recorder.permissionDenied, initial: true) { _, denied in
                guard denied else { return AppDialog.dismiss("microphone") }
                AppDialog.presentOnMain(ConfirmRequest(id: "microphone", title: String(localized: "拾音没有麦克风权限"),
                                                 message: String(localized: "请到「系统设置 → 隐私与安全性 → 麦克风」打开「拾音」，再重新开始录音。"),
                                                 confirmTitle: String(localized: "打开系统设置"), destructive: false,
                                                 onCancel: { model.recorder.permissionDenied = false }) {
                    model.recorder.permissionDenied = false
                    Recorder.openPrivacySettings()
                })
            }
            .onChange(of: model.recorder.failureMessage, initial: true) { _, message in
                guard let message else { return AppDialog.dismiss("recording") }
                AppDialog.presentOnMain(ConfirmRequest(id: "recording", title: String(localized: "录音的提醒"), message: message,
                                                 confirmTitle: String(localized: "好"), destructive: false, cancelTitle: nil) {
                    if model.recorder.failureMessage == message { model.recorder.failureMessage = nil }
                })
            }
            .overlay(alignment: .bottom) {
                VStack(spacing: 8) {
                    DeveloperIDNotice()
                    UpdateProgressToast()
                    NoticeToast()
                }
                .padding(.bottom, 72)
            }
    }
}

/// 短暂的提示消息
struct NoticeToast: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let message = model.noticeMessage {
            Text(message)
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(3))
                    if model.noticeMessage == message { model.noticeMessage = nil }
                }
        }
    }
}

/// 换成 Developer ID 签名后第一次打开（design §112.5）：macOS 会再问一次权限，先说一声。按「知道了」或开始录音时收起，只显示一次；
/// 新的用户走引导，不显示（走完引导时一起记下）
struct DeveloperIDNotice: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.developerIDNoticeShownKey) private var shown = false
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    static var applies: Bool {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "debugDeveloperIDNotice") { return true }
        #endif
        return CodeSignature.isDeveloperID
    }

    var body: some View {
        if Self.applies, hasCompletedOnboarding, !shown {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal").foregroundStyle(.secondary)
                Text("拾音改用 Apple 认证的签名，macOS 会再问一次麦克风、录制系统音频等权限，按「允许」就好。")
                Button("知道了") { shown = true }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 520)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .onChange(of: model.recorder.isRecording) { _, recording in if recording { shown = true } }
        }
    }
}

/// 更新下载中、准备安装时一直显示（design §12，4.7.1）：网络慢的时候看得出来还在下载
struct UpdateProgressToast: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.updater.state {
        case .downloading:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle")
                    Text(model.updater.progress?.text ?? model.updater.state.label).monospacedDigit()
                    Text("下载好会自动重新打开").foregroundStyle(.secondary)
                }
                if let fraction = model.updater.progress?.fraction { ProgressView(value: fraction).tint(.signal) } else { ProgressView().progressViewStyle(.linear) }
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 520)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.updater.state.label)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
        default:
            EmptyView()
        }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage("hasSeenGuide") private var hasSeenGuide = false
    @State private var dropTargeted = false

    /// 右边那一栏：人物页、多选、会议页或空白页
    @ViewBuilder
    private var detailContent: some View {
        if model.sidebarMode == .glossary && !model.showTrash && model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            // 词汇表（R129、design §103）
            GlossaryPage()
        } else if model.sidebarMode == .people && !model.showTrash && model.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            // 人物页（design §60.2）
            if let person = model.peopleOverview.first(where: { $0.id == model.selectedPerson }) {
                PersonPage(person: person).id(person.id)
            } else {
                PeopleEmptyView().toolbar { SettingsToolbarItem() }
            }
        } else if model.multiSelected.count > 1 {
            MultiSelectionView(ids: model.multiSelected).toolbar { SettingsToolbarItem() }
        } else if model.selection == nil, let id = model.selectedShared, let item = model.sharedWithMe.first(where: { $0.id == id }) {
            // 与我分享的预览（R125.5、design §99.4）
            SharedPreview(item: item).id(item.id).toolbar { SettingsToolbarItem() }
        } else if let detail = model.detail {
            // 换会议时不整页重建（GitHub #66）：工具列照旧更新内容就好，整页拆掉重建每次要多卡 0.1 秒以上；
            // 每场会议自己的状态（页眉、记录的编辑、逐字稿和提问的草稿、播放列、录音画面）在各自的 view 用 .id 换
            MeetingDetailView(detail: detail)
        } else {
            EmptyDetailView().toolbar { SettingsToolbarItem() }
        }
    }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 380)
        } detail: {
            detailContent
        }
        .dropDestination(for: URL.self) { urls, _ in
            // 浏览器拖过来的网址（网址列、页面上的链接）：打开「从网址导入」（R156.12）；文件照旧导入
            model.handleDrop(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.celadon, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onAppear {
            // 完成引导后才自动打开使用说明（只一次）
            if !hasSeenGuide && UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
                hasSeenGuide = true
                openWindow(id: "guide")
            }
        }
        // 重命名、新文件夹的弹窗（R102、design §76）
        .sheet(item: Binding(get: { model.renameTarget }, set: { model.renameTarget = $0 })) { RenameSheet(target: $0) }
        // 文件夹的自动加入条件（design §72）
        .sheet(item: Binding(get: { model.editingFolderRule.map(EditingFolder.init) }, set: { model.editingFolderRule = $0?.id })) {
            FolderRuleSheet(folderId: $0.id)
        }
        // 共用文件夹（R151、design §126.2）：拆成自己的修饰器，这一串太长时 CI 的编译器类型检查会逾时
        .modifier(SharedFolderSheets())
        // 重命名说话者（R160.2）
        .modifier(SpeakerRenameSheets())
        // 有新版时询问（R10.6）：拾音样式的弹窗（R160.1、design §135.1）
        .onChange(of: model.updater.prompt?.version, initial: true) { _, version in
            guard let version, let manifest = model.updater.prompt else { return AppDialog.dismiss("update") }
            // 更新内容只列前几项（R10.6、design §12）：tag 的说明中英各一段、每段好几条，整段放进对话框太长
            let message = [ReleaseNotes.text(manifest.notes, english: MeetingLanguage.interface == .en),
                           String(localized: "目前是 \(Updater.currentVersion)。更新时拾音会结束并重新打开，会议资料都会保留。")]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            AppDialog.presentOnMain(ConfirmRequest(id: "update", title: String(localized: "拾音 \(version) 可以更新了"), message: message,
                                             confirmTitle: String(localized: "下载并更新"), destructive: false, cancelTitle: String(localized: "稍后"),
                                             onCancel: {
                                                 model.updater.prompt = nil
                                                 UsageStats.shared.updateEvent("later")
                                             }) {
                model.updater.prompt = nil
                model.noticeMessage = String(localized: "正在下载更新，完成后拾音会自动重新打开")
                Task { await model.updater.install(manifest, model: model) }
            })
        }
        // 删除、移除、分成两场的确认（R106、design §80）：同一种弹窗，取代系统的确认对话框
        .sheet(item: Binding(get: { model.activeConfirmation }, set: { if $0 == nil { model.clearConfirmations() } })) { ConfirmSheet(request: $0) }
        .sheet(item: Binding(get: { model.editingMeeting.map(EditingMeeting.init) }, set: { model.editingMeeting = $0?.id })) {
            MeetingEditSheet(meetingId: $0.id)
        }
        .modifier(ScreenSheets())
    }
}

/// 选了两场以上的会议（R88、design §62）：能一起做的事
/// 工具列最右边的齿轮：打开设置（R108.1，同菜单列的「设置⋯」、⌘,），左边是动态的铃铛（R146.1）。每一种页面在自己工具列的最后放一个：
/// 挂在外层的话会排到「导出」「更多」前面
struct SettingsToolbarItem: ToolbarContent {
    var body: some ToolbarContent {
        // 动态的铃铛在齿轮左边（R146.1）
        ToolbarItem(placement: .primaryAction) { ActivityBellButton() }
            .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .primaryAction) { SettingsButton() }
            .sharedBackgroundVisibility(.hidden)   // 不画玻璃胶囊（design §102.1）
    }

    private struct SettingsButton: View {
        @Environment(\.openWindow) private var openWindow

        var body: some View {
            Button { openWindow.settings() } label: { Label("设置", systemImage: "gearshape") }
                .help("设置（⌘,）")
        }
    }
}

struct MultiSelectionView: View {
    @Environment(AppModel.self) private var model
    let ids: [Int64]

    /// 右键菜单里「移到文件夹 ›」的那几项（别的文件夹、新文件夹、移出）
    private var folderEntries: [MenuEntry] {
        for entry in model.meetingMenu(ids) {
            if case .submenu(let items) = entry.kind, entry.title == String(localized: "移到文件夹") { return items }
        }
        return []
    }

    var body: some View {
        ContentUnavailableView {
            Label("已选中 \(ids.count) 场会议", systemImage: "square.stack")
        } description: {
            Text("按住 ⌘ 点击可以加入或取消，按住 ⇧ 点击一次选一段。")
        } actions: {
            HStack {
                if model.showTrash {
                    Button("还原") { model.restore(ids) }
                    Button("永久删除…", role: .destructive) { model.confirmPurge = ids }
                } else {
                    // 先转录这几场（R122.3、design §96.3）：同菜单的第一项
                    if let title = model.prioritizeTitle(ids) {
                        Button(title) { model.prioritizeTranscription(ids, announce: true) }
                    }
                    // 同右键的「移到文件夹 ›」（自己画的菜单，R105.5）
                    FloatingMenuDropdown(String(localized: "移到文件夹"), systemImage: "folder", bordered: true) { folderEntries }
                        .foregroundStyle(Color.primary)   // 这个画面的按钮默认是强调色，不用（R128.6）
                    // 可以还原的不确认（R160.3、D252），做完提示
                    Button("移到垃圾桶", role: .destructive) { model.moveToTrash(ids) }
                }
            }
        }
    }
}

struct MeetingRowView: View {
    let row: MeetingRow
    let status: MeetingStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.meeting.displayTitle).lineLimit(1).contentGlyphs(row.meeting.meetingLanguage)
            HStack(spacing: 8) {
                Text(Self.shortDate(row.meeting.meetingDate)).monospacedDigit().foregroundStyle(.secondary)
                Text(status.label).foregroundStyle(color)
            }
            .font(.caption)
            if case .transcribing(let p?, _) = status {
                ProgressView(value: p).controlSize(.mini).tint(.signal)
            }
        }
        .padding(.vertical, 3)
    }

    /// 列上的日期：今年的只写月日（12/07），其他年写年月日；文件夹展开的会议也用（R101.7）
    static func shortDate(_ meetingDate: String) -> String {
        let parts = meetingDate.split(separator: "-")
        guard parts.count == 3 else { return meetingDate }
        let thisYear = String(Calendar.current.component(.year, from: Date()))
        return parts[0] == thisYear ? "\(parts[1])/\(parts[2])" : "\(parts[0])/\(parts[1])/\(parts[2])"
    }

    private var color: Color {
        switch status {
        case .recording, .failed: return .red
        case .queued, .transcribing, .summarizing, .review: return .signal
        default: return .secondary
        }
    }
}

struct EmptyDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if model.showTrash {
            ContentUnavailableView("垃圾桶", systemImage: "trash", description: Text("选一场会议来还原或永久删除。"))
        } else if model.meetings.isEmpty {
            ContentUnavailableView {
                Label("还没有会议", systemImage: "waveform")
            } description: {
                // 说明的宽度只放得下约 13 个字：自己在逗号后换行，不让它断在词中间
                Text("按「录音」开始，\n或导入录音档、视频的网址。")
            } actions: {
                // 三种添加会议的方式（R156.12）；使用说明放下面一行链接字
                VStack(spacing: 12) {
                    HStack {
                        Button("开始录音") { model.startRecording() }
                            .primaryActionStyle()
                        Button("导入文件…") { model.showFileImporter = true }
                        Button("从网址导入…") { model.showLinkImport() }
                    }
                    // 英文的三颗按钮比说明宽，不固定的话最后一颗被截断（「Import from UR…」）
                    .fixedSize()
                    HStack {
                        Button("准备会议") { model.openPreparation() }
                        Button("看使用说明") { openWindow(id: "guide") }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            }
        } else {
            ContentUnavailableView("从左边选一场会议", systemImage: "waveform",
                                   description: Text("也可以把录音档拖进来，或从网址导入（⇧⌘O）。"))
        }
    }
}
