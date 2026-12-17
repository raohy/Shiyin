import SwiftUI
import Translation

/// 录音中的画面（design §5.4、R2）：实时逐字稿＋我的笔记＋重点
struct RecordingPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.textScale) private var scale
    let detail: MeetingDetail
    @State private var followLatest = true
    @State private var liveFollow = LiveFollow()
    @State private var screenDropTargeted = false
    // 实时翻译（R132、design §106.4）：开关、问过了没、显示方式
    @AppStorage(AppSettings.liveTranslationKey) private var translating = false
    @AppStorage(AppSettings.liveTranslationAskedKey) private var translationAsked = false
    @AppStorage(AppSettings.translationDisplayKey) private var display: TranslationDisplay = .translationFirst

    var body: some View {
        #if DEBUG
        let _ = DebugMetrics.bump("recordingPanelBody")
        #endif
        let recorder = model.recorder
        VStack(spacing: 0) {
            // 计时、音量每 0.05 秒变一次，只让这一块重算（design §21.12）
            Isolated { controls(recorder) }
            if let change = recorder.languageSwitch {
                // 自动检测换了语言（design §18.8）：可以改回来
                HStack(spacing: 12) {
                    Label("听起来是\(change.to.uiName)，实时逐字稿和会议语言已经改成\(change.to.uiName)", systemImage: "globe")
                    Spacer()
                    // 翻译还关着、新的语言能翻（R132.6）
                    if translationAsked && !translating && LiveTranslator.pair(for: change.to) != nil {
                        Button("翻译成\(LiveTranslator.targetName)") { model.setTranslation(true) }
                    }
                    Button("改回\(change.from.uiName)") { recorder.switchLanguage(to: change.from) }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.signal.opacity(0.12))
            }
            if !translationAsked && LiveTranslator.pair(for: recorder.language) != nil && model.liveTranslator.status != .unavailable {
                // 第一次录外语会议（R132.6、design §106.4）：问一次，选了就记住
                HStack(spacing: 12) {
                    Label("这场是\(recorder.language.uiName)会议，要实时翻译成\(LiveTranslator.targetName)吗？", systemImage: "translate")
                    Spacer()
                    Button("不用") { model.setTranslation(false) }
                    Button("翻译") { model.setTranslation(true) }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.signal.opacity(0.12))
            }
            if recorder.idlePrompt {
                // 忘了停止录音（design §35.2、R48.1）
                HStack(spacing: 12) {
                    Label("好像没人在说话了，要停止录音吗？再 15 分钟没人说话会自动停止。", systemImage: "moon.zzz")
                    Spacer()
                    Button("继续录") { recorder.continueAfterIdle() }
                    Button("停止录音") { recorder.stop() }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.signal.opacity(0.12))
            }
            if let countdown = recorder.stopCountdown {
                // 定时停止的时间到了、倒数中（design §84、R110.3）
                HStack(spacing: 12) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Label(String(localized: "已到设置的时间，\(StopTimer.secondsLeft(countdown, now: context.date)) 秒后停止录音"),
                              systemImage: "timer")
                    }
                    Spacer()
                    Button("继续录") { model.continueAfterStopTimer() }
                        .help("取消定时停止，照常录下去")
                    Button("停止并转录") { recorder.stop() }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.signal.opacity(0.12))
            }
            if let problem = model.screenshotProblem {
                // 截不到图（design §83.2、R109.3）
                HStack(spacing: 12) {
                    Label(problem == .denied ? "要允许拾音「录制屏幕」才能截屏。粘贴、拖进来的图片不需要这个权限。"
                                             : "刚允许的权限要重新打开拾音才会生效，录完这场再重新打开。",
                          systemImage: "camera.viewfinder")
                    Spacer()
                    if problem == .denied {
                        Button("打开系统设置") { Recorder.openPrivacySettings("Privacy_ScreenCapture") }
                            .primaryActionStyle()
                    }
                    Button("知道了") { model.screenshotProblem = nil }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.signal.opacity(0.12))
            }
            if let hint = recorder.micHint {
                // 用蓝牙耳机的麦克风录现场会议（design §38.4、R58.3）
                HStack(spacing: 12) {
                    Label(hint.text, systemImage: "headphones")
                    Spacer()
                    if let builtIn = hint.builtIn {
                        Button("改用 \(builtIn.name)") { model.switchMicrophone(builtIn.uid) }
                            .primaryActionStyle()
                            .help("录音不会中断，接着用这支麦克风录；之后的录音也用这支")
                    }
                    Button("知道了") { recorder.dismissMicHint() }
                        .help("这场录音不再提示这件事")
                }
                .font(.callout)
                .controlSize(.small)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.signal.opacity(0.12))
            }
            if let hint = recorder.levelHint {
                // 收音提醒（design §26.1）
                HStack(spacing: 12) {
                    Label(recorder.text(for: hint), systemImage: hint.symbol)
                    Spacer()
                    if hint == .systemDenied {
                        // 录不到电脑声音（design §51.1、R75.2）：允许之后拾音自己接上，不用重新开始录音
                        Button("打开系统设置") { Recorder.openPrivacySettings("Privacy_AudioCapture") }
                            .primaryActionStyle()
                            .help("允许之后，拾音会自己接上电脑的声音")
                    }
                    Button("知道了") { recorder.dismissLevelHint() }
                        .help("这场录音不再提示这件事")
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.signal.opacity(0.12))
            }
            Divider()
            // 不用 HSplitView：它在 NavigationSplitView 里会把内容撑到窗口的默认宽度，窗口窄的时候左右被切掉
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    // 「实时逐字稿」和「翻译」菜单（R132、design §106.4）
                    LiveTranscriptHeader(recorder: recorder)
                    Isolated { liveTranscript(recorder) }
                }
                    .frame(minWidth: 300, maxWidth: .infinity)
                    // 拖进来的图片是这个时间点的画面（design §83.3）；其他文件照主窗口的规则（参考文件、导入）
                    .dropDestination(for: URL.self) { urls, _ in
                        let images = urls.filter { DocumentReader.kind(of: $0) == .image }
                        let others = urls.filter { DocumentReader.kind(of: $0) != .image }
                        if !images.isEmpty { model.addScreensHere(images.compactMap(ScreenImages.load)) }
                        if !others.isEmpty { model.requestImport(others) }
                        return true
                    } isTargeted: { screenDropTargeted = $0 }
                    .overlay {
                        if screenDropTargeted {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(Color.celadon, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                                .overlay(alignment: .bottom) {
                                    Label("放开就加到 \(TimeFormat.string(model.recorder.elapsed)) 的画面", systemImage: "photo.badge.plus")
                                        .font(.callout)
                                        .padding(.horizontal, 12).padding(.vertical, 6)
                                        .background(.regularMaterial, in: Capsule())
                                        .padding(16)
                                }
                                .padding(6)
                                .allowsHitTesting(false)
                        }
                    }
                Divider()
                // 右栏「我的笔记｜提问」（design §129.1、R154.1）：只换右栏，左栏的实时逐字稿不动
                VStack(alignment: .leading, spacing: 8) {
                    RecordingSideTabs(selection: Binding(get: { model.recordingSideTab }, set: { model.recordingSideTab = $0 }))
                    if model.meetingAssistance != nil {
            ScrollView { MeetingAssistancePanel(meeting: detail.meeting, recording: true).padding(.bottom, 8) }
                .frame(maxHeight: 220)
            Divider()
        }
        switch model.recordingSideTab {
                    case .notes:
                        Text("每换一行会自动加上当下的录音时间；整理时会优先纳入这些内容。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        UserNotesEditor(meetingId: detail.meeting.id!, initial: detail.meeting.userNotes) { recorder.elapsed }
                    case .ask:
                        // 自己的 body：只看问答的清单、回答中的状态（§25），不拖著录音画面重算
                        LiveAskPanel()
                    }
                }
                .padding(16)
                .frame(width: 340)
            }
        }
    }

    private func controls(_ recorder: Recorder) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Circle().fill(recorder.isPaused ? Color.secondary : .red).frame(width: 10, height: 10)
                Text(recorder.isPaused ? "已暂停" : "录音中")
                RecorderClock(recorder: recorder).foregroundStyle(.secondary)
            }
            .font(.title3)
            // 定时停止（design §84、R110）：跟麦克风菜单一起先缩（放不下时只留图标），按钮的字留到最后
            StopTimerMenu()
                .layoutPriority(-1)
            if recorder.hasMic {
                micStatus(recorder)
                // 正在用哪一支麦克风，点一下可以换（design §38.3、R58.2）；窗口窄的时候先缩这个
                MicrophoneMenu(recorder: recorder)
                    .frame(maxWidth: 180, alignment: .leading)
                    .layoutPriority(-1)
            }
            if recorder.hasSystem {
                Label { RecorderMeter(recorder: recorder, system: true) } icon: { Image(systemName: "speaker.wave.2") }
                    .help("电脑播放的声音（在线会议的对方）")
            }
            Spacer(minLength: 0)
            // 窗口窄的时候（侧边栏打开、窗口宽 960）按钮只留图标，说明放在鼠标提示。
            // 英文的字比较长，中间多一层：暂停、标记只留图标，「停止并转录」保留文字
            ViewThatFits(in: .horizontal) {
                actionButtons(recorder).labelStyle(.titleAndIcon)
                HStack(spacing: 14) {
                    HStack(spacing: 14) { pauseButton(recorder); bookmarkButton(recorder); screenshotButton; subtitleButton }.labelStyle(.iconOnly)
                    stopButton(recorder).labelStyle(.titleAndIcon)
                }
                .fixedSize()
                actionButtons(recorder).labelStyle(.iconOnly)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .overlay(alignment: .bottomLeading) {
            if let warning = warning(recorder) {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.signal)
                    .padding(.leading, 20)
                    .offset(y: 14)
            }
        }
    }

    /// 麦克风的音量；麦克风＋电脑声音时麦克风图标可以单独暂停、继续录麦克风（design §90、R116）
    @ViewBuilder
    private func micStatus(_ recorder: Recorder) -> some View {
        if recorder.canPauseMic {
            HStack(spacing: 6) {
                Button { recorder.setMicPaused(!recorder.micPaused) } label: {
                    Image(systemName: recorder.micPaused ? "mic.slash" : "mic").frame(minWidth: 20, minHeight: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(recorder.micPaused ? "继续录麦克风（⇧⌘M）" : "暂停麦克风：只录电脑声音（⇧⌘M）。用喇叭开会时避免录到回音，同一个房间的人说话也不会录到")
                .accessibilityLabel(recorder.micPaused ? "继续录麦克风" : "暂停麦克风")
                if recorder.micPaused {
                    Text("麦克风已暂停").foregroundStyle(.secondary).lineLimit(1)
                } else {
                    RecorderMeter(recorder: recorder, system: false).help("麦克风音量")
                }
            }
        } else {
            Label { RecorderMeter(recorder: recorder, system: false) } icon: { Image(systemName: "mic") }
                .help("麦克风音量")
        }
    }

    private func actionButtons(_ recorder: Recorder) -> some View {
        HStack(spacing: 14) {
            pauseButton(recorder)
            bookmarkButton(recorder)
            screenshotButton
            subtitleButton
            stopButton(recorder)
        }
        .fixedSize()
    }

    private func pauseButton(_ recorder: Recorder) -> some View {
        Button(recorder.isPaused ? "继续" : "暂停", systemImage: recorder.isPaused ? "play.fill" : "pause.fill") {
            recorder.isPaused ? recorder.resume() : recorder.pause()
        }
        .help(recorder.isPaused ? "继续录音（⇧⌘P）" : "暂停录音（⇧⌘P）")
    }

    private func bookmarkButton(_ recorder: Recorder) -> some View {
        Button("标记重点", systemImage: "star") {
            model.addBookmark(at: recorder.elapsed, meetingId: detail.meeting.id)
            model.noticeMessage = String(localized: "已标记 \(TimeFormat.string(recorder.elapsed)) 为重点")
        }
        .help("标记这个时间点（⌘B），整理时会被当成重点")
    }

    /// 会议中的画面（R109.1）：截光标所在的屏幕，拾音自己的窗口不会进去
    private var screenshotButton: some View {
        Button("截屏", systemImage: "camera.viewfinder") { model.captureScreen() }
            .help("截下光标所在的屏幕（⇧⌘S；在其他 app 里按 \(GlobalHotKey.screenshotDisplay)），整理时会一起参考")
    }

    /// 字幕窗口（R132.7、design §106.4）：开着时图标填满、加淡灰底
    private var subtitleButton: some View {
        Button("字幕", systemImage: model.subtitlesVisible ? "captions.bubble.fill" : "captions.bubble") { model.toggleSubtitles() }
            .background(Color.primary.opacity(model.subtitlesVisible ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 6))
            .help("浮动的字幕窗口，开其他 app、全屏幕时也看得到（\(GlobalHotKey.subtitleDisplay)）")
            .accessibilityValue(model.subtitlesVisible ? MeetingLanguage.ui(zh: "已打开", en: "On") : MeetingLanguage.ui(zh: "已关闭", en: "Off"))
    }

    private func stopButton(_ recorder: Recorder) -> some View {
        Button("停止并转录", systemImage: "stop.fill") { recorder.stop() }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .help("停止录音，开始正式转录")
    }

    private func warning(_ recorder: Recorder) -> String? {
        if let warning = recorder.deviceWarning { return warning }
        // 录不到电脑声音的提示（design §51.1）出现时不再讲一次
        if recorder.hasSystem && recorder.systemSilent && recorder.levelHint != .systemDenied {
            return String(localized: "超过 15 秒没有收到系统声音：请确认在线会议有声音，并在「系统设置 → 隐私与安全性 → 录制屏幕与系统录音」允许拾音")
        }
        return recorder.liveStatus.isEmpty ? nil : recorder.liveStatus
    }

    private func liveTranscript(_ recorder: Recorder) -> some View {
        #if DEBUG
        DebugMetrics.bump("liveTranscriptBuild")
        #endif
        // 每个重点只标在一段上：开始时间不晚于它的最后一段
        let starred = Set(detail.bookmarks.compactMap { mark in recorder.liveLines.last(where: { $0.start <= mark.time })?.id })
        // 截好的画面插在当下的位置（选了「插在实时逐字稿里」，design §83.4）
        let placement = ScreenPlacement.place(detail.screens, starts: recorder.liveLines.map(\.start))
        // 麦克风暂停的时段（R116.7）：还没继续的那段也放
        let pauses = MicPausePlacement.place(recorder.micPauses, starts: recorder.liveLines.map(\.start))
        // 翻好的句子（R132.1）：一句翻完才变一次；翻译关着时不放
        let translations = translating ? model.liveTranslator.translations : [:]
        let display = display
        // 点了录音中回答的出处（design §129.1）：那一句亮一下；点的时候才变
        let highlight = model.liveHighlight
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if recorder.liveLines.isEmpty && recorder.volatileText.isEmpty {
                        Text(AppSettings.liveTranscription ? "开始说话后，逐字稿会实时出现在这里。" : "实时逐字稿已在设置中关闭，录音结束后会正式转录。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(recorder.liveLines.enumerated()), id: \.element.id) { index, line in
                        if let screens = placement.before[index] {
                            ForEach(screens) { ScreenRow(screen: $0, compact: true) }
                        }
                        if let paused = pauses.before[index] {
                            ForEach(paused, id: \.start) { MicPauseRow(pause: $0, timeWidth: 52, spacing: 12, inset: 0) }
                        }
                        LiveTranscriptLineView(line: line, starred: starred.contains(line.id),
                                               translation: translations[line.id], display: display)
                    .background {
                        if highlight == line.id { RoundedRectangle(cornerRadius: 6).fill(Color.signal.opacity(0.18)).padding(-4) }
                    }
                        .id(line.id)
                    }
                    ForEach(placement.trailing) { ScreenRow(screen: $0, compact: true) }
                    ForEach(pauses.trailing, id: \.start) { MicPauseRow(pause: $0, timeWidth: 52, spacing: 12, inset: 0) }
                    // 还没定稿的文字一直在变，只让这一行重算，不拖着整份实时逐字稿（design §21.12）
                    Isolated {
                        let volatileTranslation = translating ? model.liveTranslator.volatile?.text : nil
                        if !recorder.volatileText.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text("…").frame(width: 52 * scale, alignment: .trailing).foregroundStyle(.tertiary)
                                // 识别中的那一行也先翻（R132.4），整行淡一点
                                LiveLineText(text: recorder.volatileText, translation: volatileTranslation, display: display)
                                    .opacity(0.6)
                            }
                            .id("volatile")
                            .onChange(of: [recorder.volatileText.count, volatileTranslation?.count ?? 0]) { _, _ in
                                guard followLatest else { return }
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .contentFont()   // 文字大小（design §38.5）
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // 用户往回看时不要自动滚动（R2.2）：看滚动的位置。往上卷（内容没有变短）就不跟了，回到底部再跟。
            // 位置每一点变化都在排版途中算，只有「跟不跟」变了才触发动作，状态等这一轮排版结束再改：
            // 每次都触发、当下改状态，长逐字稿的排版会一直重来，AppKit 丢例外整个 app 结束（design §25.4）
            .onScrollGeometryChange(for: Bool.self) { geometry in
                #if DEBUG
                DebugMetrics.bump("liveScrollTransform")
                #endif
                return liveFollow.update(offset: geometry.contentOffset.y, content: geometry.contentSize.height,
                                         bottom: geometry.visibleRect.maxY)
            } action: { _, follow in
                #if DEBUG
                DebugMetrics.bump("liveScrollAction")
                #endif
                DispatchQueue.main.async { if followLatest != follow { followLatest = follow } }
            }
            // 新的一句、截屏、翻好一句（那一句变高）：跟着最新时卷到底。不用动画：滚动的动画还没跑完、内容又变高再卷一次时，
            // 前一个动画会把位置往回拉一点，被当成用户往上卷，就停在旧的地方（GitHub #45）
            .onChange(of: [recorder.liveLines.count, detail.screens.count, translations.count]) { _, _ in
                guard followLatest else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            // 点了录音中回答的出处（R154.2）：不再跟着最新（同用户往上卷，「回到最新」照旧），把那一句卷到中间
            .onChange(of: model.liveJump) { _, jump in
                guard let jump else { return }
                liveFollow.following = false
                followLatest = false
                proxy.scrollTo(jump.line, anchor: .center)
            }
            .overlay(alignment: .bottomTrailing) {
                if !followLatest {
                    Button("回到最新", systemImage: "arrow.down") {
                        proxy.scrollTo("bottom", anchor: .bottom)
                        liveFollow.following = true
                        followLatest = true
                    }
                    .padding(12)
                }
            }
        }
    }
}

/// 录音画面右栏的标签页（design §129.1）；state 的 sideTab 用 rawValue（Windows 同名）
enum RecordingSideTab: String, CaseIterable, Identifiable {
    case notes, ask
    var id: String { rawValue }
    var label: String {
        switch self {
        case .notes: return String(localized: "我的笔记")
        case .ask: return String(localized: "提问")
        }
    }
}

/// 右栏上方「我的笔记｜提问」（design §129.1）：同会议页的标签页（§102.1），选到的淡灰圆角底、没选到灰字；
/// 字同左栏的「实时逐字稿」，两栏的标题对齐
struct RecordingSideTabs: View {
    @Binding var selection: RecordingSideTab
    @State private var hovered: RecordingSideTab?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(RecordingSideTab.allCases) { tab in
                let selected = tab == selection
                Button { selection = tab } label: {
                    Text(tab.label)
                        .font(.songti(16))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(selected ? Color.primary.opacity(0.09) : hovered == tab ? Color.primary.opacity(0.05) : .clear,
                                    in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? tab : (hovered == tab ? nil : hovered) }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        // 第一个字对齐下面的内容；上下的内距抵掉，跟左栏的标题同一条线
        .padding(.leading, -8)
        .padding(.vertical, -2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("标签页"))
    }
}

/// 录音中提问（design §129.1、R154）：这场录音中问过的问答、输入框；出处点了实时逐字稿卷过去。
/// 自己的 body 只看 liveQuestions、asking、hasLiveLines（送出、回答回来、第一句定稿时才变），不读实时逐字稿（§25）
struct LiveAskPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.snapshotMode) private var snapshotMode
    @State private var question = ""
    @State private var follow = AskFollow()

    private var asking: Bool { if case .live = model.asking { true } else { false } }
    private static var caption: String { String(localized: "根据实时逐字稿：错字还没校正、还没分说话者") }

    var body: some View {
        #if DEBUG
        let _ = DebugMetrics.bump("liveAskPanelBody")
        #endif
        VStack(alignment: .leading, spacing: 8) {
            if snapshotMode {
                list(nil)
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { proxy in
                    ScrollView { list(proxy) }
                        .onChange(of: model.liveQuestions.count) { old, new in
                            if new > old, let last = model.liveQuestions.last?.id { withAnimation { proxy.scrollTo(last, anchor: .top) } }
                        }
                        .followingAsk(follow, asking: asking && model.askStream.request?.replacing == nil, proxy: proxy)
                }
            }
            input
        }
        .onAppear(perform: restoreQuestion)
        .onChange(of: model.askRestore) { _, _ in restoreQuestion() }
    }

    /// 还没出字就停止的那一题：问题放回输入框（R161.3）
    private func restoreQuestion() {
        // 只拿这场的（停止时是别场、或已经离开录音画面的，不放进这场的输入框）
        guard let restore = model.askRestore, case .live(let id) = restore.target, id == model.recorder.meetingId else { return }
        question = restore.question
        model.askRestore = nil
    }

    /// 这场录音失败的那一题（R161.4）：上一场录音失败、没清掉的不显示在这里（按重试会问到上一场；2026-12-15 发版前的 code review）
    private var failure: AskFailure? {
        guard let failure = model.askFailure, failure.request.replacing == nil, case .live(let id) = failure.request.target,
              id == model.recorder.meetingId else { return nil }
        return failure
    }

    private func list(_ proxy: ScrollViewProxy?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.liveQuestions.isEmpty && !asking && failure == nil {
                Text("问这场会议到目前为止说过的内容。回答根据实时逐字稿，点时间点就卷到那一句。")
                    .contentFont(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.liveQuestions) { record in
                QuestionView(record: record, isLast: record.id == model.liveQuestions.last?.id, caption: Self.caption) { time in
                    model.jumpLive(to: time)
                }
                .id(record.id)
            }
            // 新问的那一题（重新回答的画在原本的位置）、失败的那一题（R161.1、R161.4）
            if asking, model.askStream.request?.replacing == nil {
                StreamingQuestionView(caption: Self.caption, onCitation: { model.jumpLive(to: $0) },
                                      onGrow: { if follow.following { proxy?.scrollTo("asking", anchor: .top) } }).id("asking")
            } else if let failure {
                FailedQuestionView(failure: failure).id("failure")
            }
        }
        .contentFont()   // 文字大小（design §38.5）
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 输入框和「提问」；不能问时禁用、写原因（R154.3）。整理工具的问题同会议页用警示的样子，其他是一般的灰字
    private var input: some View {
        let reason = model.liveAskUnavailableReason
        let providerProblem = reason != nil && reason == model.askUnavailableReason
        return VStack(alignment: .leading, spacing: 6) {
            quickQuestions(reason)
            if let reason {
                if providerProblem {
                    Label(reason, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Color.signal)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                TextField(String(localized: "问到目前为止的内容"), text: $question, axis: .vertical)
                    .textFieldStyle(.sheet)
                    .lineLimit(1...4)
                    .disabled(reason != nil)
                    .onSubmit(submit)
                Button("提问", action: submit)
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .disabled(!canSubmit(reason))
                if !model.liveQuestions.isEmpty {
                    // 同会议页的提问（R105.5）：「⋯」清除这场的问答记录
                    FloatingMenuDropdown(name: String(localized: "更多"), chevron: false, help: String(localized: "更多"), entries: {
                        [.action(String(localized: "清除问答记录"), icon: "trash", destructive: true, {
                            if let id = model.recorder.meetingId { model.clearQuestions(meetingId: id); model.loadLiveQuestions() }
                        })]
                    }) {
                        Image(systemName: "ellipsis").frame(width: 18, height: 18)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 常用的问题（R162.4）：点了直接问；不能问、正在回答时禁用，提示写原因
    private func quickQuestions(_ reason: String?) -> some View {
        let blocked = reason ?? (model.asking != nil ? String(localized: "正在回答上一个问题") : nil)
        return FlowLayout(spacing: 6) {
            ForEach(LiveAsk.quickQuestions, id: \.label) { item in
                Button(item.label) { model.askLive(item.question) }
                    .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                    .disabled(blocked != nil)
                    .help(blocked ?? item.question)
            }
        }
    }

    private func canSubmit(_ reason: String?) -> Bool {
        reason == nil && model.asking == nil && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        guard canSubmit(model.liveAskUnavailableReason) else { return }
        if model.askLive(question) { question = "" }
    }
}

struct LiveTranscriptLineView: View {
    @Environment(\.textScale) private var scale
    let line: LiveTranscriptDisplay.Line
    let starred: Bool
    var translation: String? = nil
    var display: TranslationDisplay = .translationFirst

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(TimeFormat.string(line.start)).contentFont(.callout, monospacedDigit: true).foregroundStyle(Color.celadon)
                .frame(width: 52 * scale, alignment: .trailing)
            LiveLineText(text: line.text, translation: translation, display: display).textSelection(.enabled)
            if line.reviewed { Text("已复核").font(.caption2).foregroundStyle(.secondary) }
            if starred { Image(systemName: "star.fill").foregroundStyle(Color.signal).contentFont(.caption) }
        }
    }
}

/// 实时逐字稿要不要跟着最新（R2.2、design §25）：滚动的位置一变就算一次，记着上一次的位置；
/// 不是 @Observable，在排版途中改它不会让画面重算
final class LiveFollow {
    var following = true
    private var last: (offset: CGFloat, content: CGFloat)?

    /// offset 卷了多少、content 内容多高、bottom 看得到的底部在哪
    func update(offset: CGFloat, content: CGFloat, bottom: CGFloat) -> Bool {
        defer { last = (offset, content) }
        if bottom >= content - 40 {
            following = true
        } else if let last, offset < last.offset - 1, content >= last.content {
            following = false
        }
        return following
    }
}

/// 录音的经过时间：在自己的 body 里读，整秒变了只重算这一个 Text（design §25）
struct RecorderClock: View {
    let recorder: Recorder
    var body: some View { Text(TimeFormat.string(Double(recorder.elapsedSeconds))).monospacedDigit() }
}

/// 录音的音量条（design §25）：AppKit 的 view 自己定时读音量，不经过 SwiftUI 的更新。
/// DEBUG 截屏（ImageRenderer 画不出 AppKit 的 view）时用 SwiftUI 的 VUMeter
struct RecorderMeter: View {
    @Environment(\.snapshotMode) private var snapshotMode
    let recorder: Recorder
    let system: Bool
    var segments = 14

    var body: some View {
        if snapshotMode {
            VUMeter(level: system ? recorder.systemLevel : recorder.micLevel, segments: segments)
        } else {
            LevelMeter(segments: segments) { [recorder, system] in system ? recorder.systemLevel : recorder.micLevel }
        }
    }
}

/// 让内容在自己的 body 里算：里面读到、一直在变的资料（计时、音量、播放位置、还没定稿的文字）
/// 只会让这一块重算，不会拖着外面整个画面一起重算（design §21.12）
struct Isolated<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// 实时逐字稿上方一列（R132.1、design §106.4）：左边「实时逐字稿」，右边能翻时是「翻译」菜单。
/// 翻译的开始、新的句子跟著录音走（AppModel，§106.3），这里只放语言下载的系统确认
struct LiveTranscriptHeader: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.liveTranslationKey) private var on = false
    let recorder: Recorder

    var body: some View {
        let translator = model.liveTranslator
        // 标题同右边的「我的笔记」，两栏的标题对齐
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("实时逐字稿").font(.songti(16))
            Spacer(minLength: 0)
            if LiveTranslator.pair(for: recorder.language) != nil && translator.status != .unavailable {
                Group {
                    if case .failed(let reason) = translator.status {
                        Text("翻译暂时无法使用：\(reason)").lineLimit(1).truncationMode(.tail)
                    } else if on && translator.downloadConfiguration != nil {
                        Text("正在准备翻译的语言…")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                TranslationMenu().font(.callout)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .frame(maxWidth: .infinity)
        // 语言还没下载：打开开关时跳出系统的下载确认（design §106.3）
        .translationTask(translator.downloadConfiguration) { session in
            do {
                try await session.prepareTranslation()
                translator.downloadFinished(true)
            } catch {
                translator.downloadFinished(false)
            }
        }
    }
}

/// 实时逐字稿的一句（design §106.4）：照显示方式排原文和译文；原文用会议语言的字体
struct LiveLineText: View {
    let text: String
    let translation: String?
    let display: TranslationDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let translation {
                switch display {
                case .translationFirst:
                    Text(translation).fixedSize(horizontal: false, vertical: true)
                    Text(text).contentFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).meetingText()
                case .originalFirst:
                    Text(text).fixedSize(horizontal: false, vertical: true).meetingText()
                    Text(translation).contentFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                case .translationOnly:
                    Text(translation).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                // 还没有译文：原文照常（只看翻译时灰色），译文来了再换
                Text(text).foregroundStyle(display == .translationOnly ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true).meetingText()
            }
        }
    }
}
