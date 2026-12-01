import SwiftUI
import Translation

/// 录音中的画面（design §5.4、R2）：实时逐字稿＋我的笔记＋重点
struct RecordingPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                            .buttonStyle(.borderedProminent)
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
                            .buttonStyle(.borderedProminent)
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
                            .buttonStyle(.borderedProminent)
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
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView { MeetingAssistancePanel(meeting: detail.meeting, recording: true).padding(.bottom, 8) }
                    Divider()
                    Text("我的笔记").font(.songti(16))
                    Text("每换一行会自动加上当下的录音时间；整理时会优先纳入这些内容。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    UserNotesEditor(meetingId: detail.meeting.id!, initial: detail.meeting.userNotes) { recorder.elapsed }
                        .frame(height: 140)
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
                        .id(line.id)
                    }
                    ForEach(placement.trailing) { ScreenRow(screen: $0, compact: true) }
                    ForEach(pauses.trailing, id: \.start) { MicPauseRow(pause: $0, timeWidth: 52, spacing: 12, inset: 0) }
                    // 还没定稿的文字一直在变，只让这一行重算，不拖着整份实时逐字稿（design §21.12）
                    Isolated {
                        if !recorder.volatileText.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text("…").frame(width: 52 * scale, alignment: .trailing).foregroundStyle(.tertiary)
                                // 识别中的那一行也先翻（R132.4），整行淡一点
                                LiveLineText(text: recorder.volatileText, translation: translating ? model.liveTranslator.volatile?.text : nil, display: display)
                                    .opacity(0.6)
                            }
                            .id("volatile")
                            .onChange(of: recorder.volatileText.count) { _, _ in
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
            .onChange(of: recorder.liveLines) { _, _ in
                guard followLatest else { return }
                if reduceMotion { proxy.scrollTo("bottom", anchor: .bottom) }
                else { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
            .onChange(of: detail.screens.count) { _, _ in
                guard followLatest else { return }
                if reduceMotion { proxy.scrollTo("bottom", anchor: .bottom) }
                else { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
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

/// 用户笔记（R2.3）：换行时自动加上时间点，停下来 0.8 秒后存档
struct UserNotesEditor: View {
    @Environment(AppModel.self) private var model
    let meetingId: Int64
    let initial: String
    let now: () -> Double?
    @State private var text = ""
    @State private var savedText = ""
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        TextEditor(text: $text).meetingText()
            .contentFont()   // 文字大小（design §38.5）
            .scrollContentBackground(.hidden)
            .padding(8)
            .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .onAppear {
                text = initial
                savedText = initial
            }
            .onChange(of: text) { old, new in
                if let stamp = now().map({ "[\(TimeFormat.string($0))] " }) {
                    if old.isEmpty && !new.isEmpty && !new.hasPrefix("[") {
                        text = stamp + new
                        return
                    }
                    if new.count == old.count + 1 && new.hasSuffix("\n") {
                        text = new + stamp
                        return
                    }
                }
                guard new != savedText else { return }
                saveTask?.cancel()
                saveTask = Task {
                    try? await Task.sleep(for: .milliseconds(800))
                    guard !Task.isCancelled else { return }
                    save()
                }
            }
            .onDisappear {
                saveTask?.cancel()
                // 只有用户改过才存，避免用旧内容盖掉别处写进去的笔记
                if text != savedText { save() }
            }
            // 别处改了笔记（例如导入 Markdown 笔记）：换成新的内容，不然下一次存档会盖回旧的
            .onChange(of: initial) { _, new in
                guard new != savedText else { return }
                saveTask?.cancel()
                text = new
                savedText = new
            }
    }

    private func save() {
        savedText = text
        model.saveUserNotes(meetingId, text)
    }
}

/// 逐字稿顶部的「我的笔记」（R44.3，design §33.1）：默认收起，标签写有几行；展开是录音中同一个编辑器，播放时换行会加上播放时间。
/// 展开状态只记这次选中期间（AppModel.userNotesExpanded，换会议收起）
struct UserNotesDisclosure: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail

    /// 有字的行数
    private var lineCount: Int {
        detail.meeting.userNotes.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { model.userNotesExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "note.text").foregroundStyle(.secondary)
                        Text(lineCount > 0 ? String(localized: "我的笔记（\(lineCount) 行）") : String(localized: "写笔记")).font(.callout)
                        Image(systemName: model.userNotesExpanded ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !detail.bookmarks.isEmpty {
                    // 每个标记：跳过去、重命名、删除（R100）；自己画的菜单（R105.5）
                    let title = String(localized: "重点标记 \(detail.bookmarks.count)")
                    FloatingMenuDropdown(title, bordered: true) { [model, bookmarks = detail.bookmarks] in
                        bookmarks.map { bookmark in
                            .submenu("\(TimeFormat.string(bookmark.time)) \(bookmark.label)", icon: "star", [
                                .action(String(localized: "跳到这里"), icon: "play") { model.player.seek(to: bookmark.time) },
                                .action(String(localized: "重命名…"), icon: "pencil") { if let id = bookmark.id { model.renameTarget = .bookmark(id) } },
                                .divider,
                                .action(String(localized: "删除"), icon: "trash", destructive: true) { if let id = bookmark.id { model.deleteBookmark(id) } },
                            ])
                        }
                    }
                    .font(.callout)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            if model.userNotesExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    // 不能加 fixedSize：量最小高度时会用很窄的宽度，算出很高的高度，整个窗口的内容被往上推（2026-11-05 用户看到）
                    Text("播放录音时换行，会自动加上当下的播放时间。整理时 AI 会参考这些笔记；改完之后可以从「更多 → 重新处理」选「刷新会议记录」。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    UserNotesEditor(meetingId: detail.meeting.id!, initial: detail.meeting.userNotes) {
                        model.player.isPlaying ? model.player.currentTime : nil
                    }
                    .frame(height: 180)
                    .id(detail.meeting.id)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
                .frame(maxWidth: 760, alignment: .leading)
            }
        }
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

/// 录音画面的麦克风名称（design §38.3、R58.2）：写出实际在收音的那一支，点一下从清单换，录音不中断。
/// 自己画的菜单（R105.5）；名字放不下时从中间截掉（窗口窄的时候先缩这个），所以不用固定大小的 FloatingMenuDropdown
struct MicrophoneMenu: View {
    @Environment(AppModel.self) private var model
    let recorder: Recorder
    @State private var box = MenuAnchorBox()
    @State private var hovering = false

    var body: some View {
        let current = recorder.micDevice
        Button {
            if let view = box.view { FloatingMenuController.shared.show(entries(), below: view) }
        } label: {
            HStack(spacing: 4) {
                Text(current?.name ?? String(localized: "麦克风")).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(hovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .background(MenuAnchor(box: box))
        }
        .buttonStyle(.borderless)
        .onHover { hovering = $0 }
        .help(current.map { String(localized: "正在用「\($0.name)」收音，点一下可以换") } ?? String(localized: "点一下可以换麦克风"))
        .accessibilityLabel(String(localized: "麦克风：\(current?.name ?? "")"))
        #if DEBUG
        .onAppear { FloatingMenuDropdownRegistry.shared.add(String(localized: "麦克风"), box: box, entries: entries) }
        #endif
    }

    /// 暂停麦克风、系统默认、每一支麦克风（正在用的打勾）
    private func entries() -> [MenuEntry] {
        let monitor = MicrophoneMonitor.shared, recorder = recorder, model = model
        var items: [MenuEntry] = []
        // 单独暂停麦克风、电脑声音照录（design §90、R116）
        if recorder.canPauseMic {
            items.append(.action(recorder.micPaused ? String(localized: "继续录麦克风") : String(localized: "暂停麦克风（只录电脑声音）"),
                                 icon: recorder.micPaused ? "mic" : "mic.slash") { recorder.setMicPaused(!recorder.micPaused) })
            items.append(.divider)
        }
        items.append(.action(monitor.defaultInput.map { String(localized: "系统默认（\($0.name)）") } ?? String(localized: "系统默认")) {
            model.switchMicrophone("")
        })
        items.append(.divider)
        let current = recorder.micDevice?.uid
        items += monitor.inputs.map { device in
            .action(device.name, icon: device.uid == current ? "checkmark" : nil) { model.switchMicrophone(device.uid) }
        }
        return items
    }
}

// MARK: - 定时停止（design §84、R110）

/// 定时停止的菜单内容：「文件」菜单、菜单列的小窗口（系统菜单）；录音画面用同样内容的 `entries`（自己画的菜单）
struct StopTimerMenuItems: View {
    let model: AppModel
    /// 「指定时间…」要先打开主窗口（从菜单列、「文件」菜单）；录音画面本来就在主窗口里，不用（也不抢前景）
    var opensWindow = true

    var body: some View {
        let recorder = model.recorder
        if let stopAt = recorder.stopAt {
            Text("\(StopTimer.label(stopAt)) 自动停止录音")
            Divider()
        }
        ForEach(StopTimer.presets, id: \.minutes) { preset in
            Button(preset.title) { model.setStopTimer(minutes: preset.minutes) }
        }
        Button("指定时间…") {
            if opensWindow { model.openStopTimerSheet() } else { model.showStopTimerSheet = true }
        }
        if recorder.stopAt != nil {
            Divider()
            Button("取消定时停止") { model.setStopTimer(nil) }
        }
    }

    /// 同上的内容给自己画的菜单（录音画面，R105.5）
    @MainActor
    static func entries(_ model: AppModel, opensWindow: Bool) -> [MenuEntry] {
        var items: [MenuEntry] = []
        if let stopAt = model.recorder.stopAt {
            items += [.header(String(localized: "\(StopTimer.label(stopAt)) 自动停止录音")), .divider]
        }
        items += StopTimer.presets.map { preset in .action(preset.title) { model.setStopTimer(minutes: preset.minutes) } }
        items.append(.action(String(localized: "指定时间…"), icon: "clock") {
            if opensWindow { model.openStopTimerSheet() } else { model.showStopTimerSheet = true }
        })
        if model.recorder.stopAt != nil {
            items += [.divider, .action(String(localized: "取消定时停止"), icon: "xmark.circle") { model.setStopTimer(nil) }]
        }
        return items
    }
}

/// 录音画面计时旁边的菜单：没设置时写「定时停止」，设置了写「15:30 停止」；放不下时只留图标（说明在滑过提示）
struct StopTimerMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ViewThatFits(in: .horizontal) {
            menu.labelStyle(.titleAndIcon)
            menu.labelStyle(.iconOnly)
        }
    }

    private var menu: some View {
        let stopAt = model.recorder.stopAt
        let help = stopAt.map { String(localized: "\(StopTimer.label($0)) 自动停止录音（还有 \(StopTimer.remaining($0))），点一下可以改或取消") }
            ?? String(localized: "时间到自动停止录音并转录")
        return FloatingMenuDropdown(name: String(localized: "定时停止"), help: help,
                                    entries: { [model] in StopTimerMenuItems.entries(model, opensWindow: false) }) {
            Label {
                if let stopAt { Text("\(StopTimer.label(stopAt)) 停止") } else { Text("定时停止") }
            } icon: {
                Image(systemName: "timer")
            }
        }
        .accessibilityLabel(stopAt.map { String(localized: "\(StopTimer.label($0)) 自动停止录音") } ?? String(localized: "定时停止"))
    }
}

/// 「指定时间…」：输入几点几分（共用的弹窗，design §80）
struct StopTimerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        let time = StopTimer.parse(text)
        VStack(alignment: .leading, spacing: 18) {
            // 说明行写还有多久，跟着时间走
            TimelineView(.periodic(from: .now, by: 1)) { context in
                SheetHeader(title: String(localized: "定时停止录音"), subtitle: hint(time, now: context.date))
            }
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(String(localized: "停止的时间"))
                SheetTextField(placeholder: "15:30", text: $text, focusOnAppear: true) { if let time { save(time) } }
            }
            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(SheetPillButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                // 「设置」在别处是名词（Settings），这里是动词
                Button(MeetingLanguage.ui(zh: "设置", en: "Set")) { if let time { save(time) } }
                    .buttonStyle(SheetPillButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(time == nil)
            }
        }
        .sheetChrome()
        .onAppear { text = model.recorder.stopAt.map { StopTimer.clock($0) } ?? StopTimer.defaultTime() }
        // 弹窗开着时录音停了（按了停止、时间到）：不用设了
        .onChange(of: model.recorder.isRecording) { _, recording in if !recording { dismiss() } }
    }

    /// 说明行：几点停、还有多久；格式不对时说要怎么写
    private func hint(_ time: (hour: Int, minute: Int)?, now: Date) -> String {
        guard let time else {
            return text.trimmingCharacters(in: .whitespaces).isEmpty
                ? String(localized: "输入几点几分，到时间自动停止录音并转录。") : String(localized: "请输入像 15:30 的时间。")
        }
        let date = StopTimer.next(hour: time.hour, minute: time.minute, after: now)
        let clock = StopTimer.clock(date), remaining = StopTimer.remaining(date, now: now)
        return Calendar.current.isDate(date, inSameDayAs: now)
            ? String(localized: "今天 \(clock) 自动停止录音并转录（\(remaining)后）。")
            : String(localized: "明天 \(clock) 自动停止录音并转录（\(remaining)后）。")
    }

    private func save(_ time: (hour: Int, minute: Int)) {
        model.setStopTimer(StopTimer.next(hour: time.hour, minute: time.minute, after: Date()))
        dismiss()
    }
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
