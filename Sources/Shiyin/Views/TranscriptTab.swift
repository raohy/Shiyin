import SwiftUI
import Translation

/// 逐字稿标签页（R4）：时间点跳播、播放时高亮跟随、搜索、单段编辑、全文取代
struct TranscriptTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.snapshotMode) private var snapshotMode
    @Environment(\.textScale) private var scale
    let detail: MeetingDetail

    @State private var query = ""
    @State private var matchCursor = 0
    /// 按一次上一个、下一个加一（design §85）：只有一段符合时光标不变，滚动要看这个
    @State private var matchJump = 0
    /// 目前跳到的那一段（R111.3）：光标换了才设，每一列不用重算 matches
    @State private var currentMatch: Int64?
    @State private var editingId: Int64?
    /// 编辑中那一句的文字：只有输入框（SegmentEditField）读，打字时不重算整份逐字稿（GitHub #66）
    @State private var edit = SegmentEditBuffer()
    @State private var showReplace = false
    @State private var showCorrectionGroups = false
    /// 播放中的段落。由 PlaybackFollower 在换段时才更新，只有每一列的时间点、底色读它，换段时整份列表不重算（design §21.12、GitHub #62）
    @State private var playing = PlayingSegment()
    /// 看得到的段落（不让 SwiftUI 观察，滚动时一直变）；正在播的那一段被卷出画面就先不跟（GitHub #62），按「回到播放位置」或卷回来再跟
    @State private var visibleRows = VisibleRows()
    @State private var followPaused = false
    @State private var speakerFilter: Int?
    /// 拆成两句（design §46.2）：正在拆的那一句、光标的位置（UTF-16）、前半句、后半句的说话者（nil 是新的说话者）
    @State private var splittingId: Int64?
    @State private var splitOffset: Int?
    @State private var splitHead: Int?
    @State private var splitTarget: Int?
    @FocusState private var searchFocused: Bool
    /// 原文／精简（R96、design §70）
    @AppStorage(AppSettings.transcriptViewKey) private var transcriptView = "original"
    private var cleanMode: Bool { transcriptView == "clean" }
    /// 翻译（R132.9、design §106.6）：同录音中的开关、显示方式
    @AppStorage(AppSettings.liveTranslationKey) private var translateOn = false
    @AppStorage(AppSettings.translationDisplayKey) private var translationDisplay: TranslationDisplay = .translationFirst
    private var canTranslate: Bool { LiveTranslator.pair(for: detail.meeting.meetingLanguage) != nil }
    /// 这一段要显示的译文（翻译关着、还没翻好是 nil）
    private func translation(of text: String) -> String? {
        guard translateOn, canTranslate, model.transcriptTranslation.meetingId == detail.meeting.id else { return nil }
        return model.transcriptTranslation.texts[text]
    }
    /// 显示中的那一份（原文或精简）的文字：要翻的就是这些
    private var translationSources: [String] {
        let clean = cleanMode && !detail.cleanLines.isEmpty
        return detail.segments.map { segment in clean ? (segment.id.flatMap { detail.cleanLines[$0] } ?? segment.text) : segment.text }
    }
    /// 翻译工作的键：会议、开关、显示的内容变了才重排
    private struct TranslationRequest: Equatable {
        var meetingId: Int64?
        var enabled: Bool
        var fingerprint: Int
    }
    private var translationRequest: TranslationRequest {
        var hasher = Hasher()
        let sources = canTranslate && translateOn ? translationSources : []
        for text in sources { hasher.combine(text) }
        return TranslationRequest(meetingId: detail.meeting.id, enabled: translateOn && canTranslate, fingerprint: hasher.finalize())
    }

    init(detail: MeetingDetail, speakerFilter: Int? = nil) {
        self.detail = detail
        _speakerFilter = State(initialValue: speakerFilter)
    }

    private var visibleSegments: [Segment] {
        // 精简：整句都是赘字的那句不显示（R96.1）
        let segments = cleanMode && !detail.cleanLines.isEmpty
            ? detail.segments.filter { segment in segment.id.map { detail.cleanLines[$0] != "" } ?? true } : detail.segments
        guard let speakerFilter else { return segments }
        return segments.filter { $0.speaker == speakerFilter }
    }

    /// 这一句在列表里（没有被说话者筛选、精简版藏起来；规则同 visibleSegments）
    private func isListed(_ id: Int64) -> Bool {
        if cleanMode, !detail.cleanLines.isEmpty, detail.cleanLines[id] == "" { return false }
        guard let speakerFilter else { return true }
        return detail.segmentIndex[id].map { detail.segments[$0].speaker == speakerFilter } ?? false
    }

    /// 正在播的那一句被卷出画面就马上出现「回到播放位置」、卷回来就收起（GitHub #68：原本要等播到下一句才出现，长的句子等很久）。
    /// - 自动卷过去的动画还在跑时不算（要卷到的那一句还没进画面），动画跑完再判断一次
    /// - 一列都不算看得到时不判断：比画面高很多的长句占满画面时，每一列都不到 30%
    /// - 可见性的回呼在排版途中，等这一轮排版完才改状态（§25.4）
    private func syncFollowPaused() {
        guard model.player.isPlaying, editingId == nil, playing.id != nil, !visibleRows.ids.isEmpty else { return }
        let wait = 0.6 - Date.now.timeIntervalSince(visibleRows.autoScrolledAt)
        if wait > 0 {
            guard !visibleRows.recheckPending else { return }
            visibleRows.recheckPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.05) {
                visibleRows.recheckPending = false
                syncFollowPaused()
            }
            return
        }
        DispatchQueue.main.async {
            guard model.player.isPlaying, editingId == nil, let id = playing.id else { return }
            let paused = !visibleRows.ids.contains(id) && isListed(id)
            if followPaused != paused { followPaused = paused }
        }
    }

    private var matches: [Int64] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return visibleSegments.filter { $0.text.localizedCaseInsensitiveContains(q) }.compactMap(\.id)
    }

    private var pendingCorrections: Int { detail.corrections.filter { $0.status == "pending" }.count }

    /// 有重点标记落在里面的句子（R8.5）
    private var bookmarkedSegments: Set<Int64> { Set(detail.bookmarks.compactMap { detail.bookmarkSegmentId(at: $0.time) }) }

    var body: some View {
        #if DEBUG
        let _ = DebugMetrics.bump("transcriptBody")
        #endif
        VStack(spacing: 0) {
            searchBar
                // 翻译（design §106.6）：会议、开关、显示的内容换了就重排；语言还没下载时跳出系统的下载确认
                .task(id: translationRequest) {
                    guard let id = detail.meeting.id else { return }
                    await model.transcriptTranslation.update(meetingId: id, language: detail.meeting.meetingLanguage,
                                                             sources: translateOn && canTranslate ? translationSources : [],
                                                             enabled: translateOn && canTranslate)
                }
                .translationTask(model.transcriptTranslation.downloadConfiguration) { session in
                    do {
                        try await session.prepareTranslation()
                        model.transcriptTranslation.downloadFinished(true)
                    } catch {
                        model.transcriptTranslation.downloadFinished(false)
                    }
                }
            Divider()
            // 我的笔记收在逐字稿顶部（R44.3，design §33.1）
            UserNotesDisclosure(detail: detail)
            Divider()
            if model.canUpgradeTranscript(detail.meeting) && model.detailStatus?.isActive != true {
                upgradeBar
                Divider()
            }
            if detail.showsSpeakerHint && model.detailStatus?.isActive != true {
                speakerHintBar
                Divider()
            }
            if pendingCorrections > 0 && !snapshotMode {
                correctionBar
                Divider()
            }
            if detail.segments.isEmpty {
                Text(model.detailStatus?.isActive == true ? "转录完成后，逐字稿会出现在这里。" : "没有逐字稿。")
                    .foregroundStyle(.secondary)
                    .padding(32)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // 还没有逐字稿时，录音中截的画面照样看得到（design §83.4）
                if !detail.screens.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(detail.screens) { ScreenRow(screen: $0, highlighted: $0.id == model.highlightScreen) }
                        }
                        .contentFont()
                        .frame(maxWidth: 760 * scale, alignment: .leading)
                        .padding(.horizontal, 20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer()
            } else if cleanMode && detail.cleanLines.isEmpty {
                cleanPlaceholder
                Spacer()
            } else if snapshotMode {
                let bookmarked = bookmarkedSegments
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(visibleSegments.prefix(18)) { segment in row(segment, bookmarked: bookmarked) }
                }
                .contentFont()   // 文字大小（design §38.5）
                .frame(maxWidth: 760 * scale, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let segments = visibleSegments
                let bookmarked = bookmarkedSegments
                // 会议中的画面夹在逐字稿里（design §83.4）
                let placement = ScreenPlacement.place(detail.screens, starts: segments.map(\.start))
                // 麦克风暂停的时段（R116.7、design §90.2）也照时间夹进去
                let pauses = MicPausePlacement.place(detail.micPauses, starts: segments.map(\.start))
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                                if let screens = placement.before[index] {
                                    ForEach(screens) { screenRow($0) }
                                }
                                if let paused = pauses.before[index] {
                                    ForEach(paused, id: \.start) { MicPauseRow(pause: $0) }
                                }
                                row(segment, bookmarked: bookmarked)
                                    .id(segment.id)
                            }
                            ForEach(placement.trailing) { screenRow($0) }
                            ForEach(pauses.trailing, id: \.start) { MicPauseRow(pause: $0) }
                        }
                        .scrollTargetLayout()
                        .contentFont()   // 文字大小（design §38.5）
                        .frame(maxWidth: 760 * scale, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onScrollTargetVisibilityChange(idType: Int64?.self, threshold: 0.3) { ids in
                        visibleRows.ids = Set(ids.compactMap { $0 })
                        syncFollowPaused()
                        #if DEBUG
                        DebugMetrics.bump("transcriptVisibleRows")
                        #endif
                    }
                    // 换段时卷到播放中的那一段（在这里算，不让整份列表看播放的段落）。用户把正在播的那一段卷出画面（往前、往后看）就先不跟，
                    // 不然每换一段就被拉回来（GitHub #62）；在时间轴、时间点换了位置照样卷过去
                    .background {
                        PlaybackFollower(detail: detail, playing: playing) { id, previous, jumped in
                            guard model.player.isPlaying, editingId == nil else { return }
                            if !jumped, let previous, !visibleRows.ids.contains(previous), !visibleRows.ids.contains(id) {
                                if !followPaused { followPaused = true }
                                return
                            }
                            if followPaused { followPaused = false }
                            // 跳到正在播的同一句：看得到就不用卷（拖时间轴时一直收到）
                            if id == previous, visibleRows.ids.contains(id) { return }
                            #if DEBUG
                            DebugMetrics.bump("playbackFollowScroll")
                            #endif
                            visibleRows.autoScrolledAt = .now
                            if reduceMotion { proxy.scrollTo(id, anchor: .center) }
                            else { withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) } }
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if followPaused && model.player.isPlaying {
                            Button("回到播放位置", systemImage: "scope") {
                                followPaused = false
                                visibleRows.autoScrolledAt = .now
                                if let id = playing.id { proxy.scrollTo(id, anchor: .center) }
                            }
                            .padding(12)
                        }
                    }
                    .onChange(of: model.player.isPlaying) { _, _ in syncFollowPaused() }
                    .onChange(of: matchJump) { _, _ in
                        if let currentMatch { proxy.scrollTo(currentMatch, anchor: .center) }
                    }
                    .onChange(of: query) { _, _ in
                        matchCursor = 0
                        currentMatch = matches.first
                        if let first = matches.first { proxy.scrollTo(first, anchor: .center) }
                    }
                    // 单段编辑的草稿（design §21.15、R20.6）：换标签页、换会议、结束拾音都还在
                    .onAppear(perform: restoreEditDraft)
                    .onDisappear {
                        edit.draftTask?.cancel()
                        saveEditDraft()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .flushDrafts)) { _ in
                        edit.draftTask?.cancel()
                        saveEditDraft()
                    }
                    #if DEBUG
                    .onChange(of: model.debugEditSegment) { _, id in
                        if let segment = detail.segments.first(where: { $0.id == id }) { startEdit(segment) }
                        model.debugEditSegment = nil
                    }
                    #endif
                    .onChange(of: model.splitRequest, initial: true) { _, id in
                        guard let id else { return }
                        model.splitRequest = nil
                        startSplit(id)
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(150))
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                    .onChange(of: model.highlightScreen, initial: true) { _, id in
                        guard let id else { return }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(150))
                            proxy.scrollTo("screen-\(id)", anchor: .center)
                        }
                    }
                    .onChange(of: model.highlightSegment, initial: true) { _, id in
                        guard let id else { return }
                        // 要跳到的段落被说话者筛选藏起来时，先取消筛选
                        if !visibleSegments.contains(where: { $0.id == id }) { speakerFilter = nil }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(150))
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showReplace) {
            ReplaceSheet(initialFind: query)
        }
        // 正在改一段时别台的版本先不套用（design §117.3）
        .holdsCloudUpdates(detail.meeting.id!, while: editingId != nil)
        // 合并、改说话者后筛选的那位不见了：回到所有说话者
        .onChange(of: detail.speakers.keys.sorted()) { _, keys in
            if let speakerFilter, !keys.contains(speakerFilter) { self.speakerFilter = nil }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索逐字稿", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    // ⇧Return 是上一个（R111.2）：onSubmit 拿不到修饰键，看送来的这个事件
                    .onSubmit { step(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1) }
                if !query.isEmpty {
                    Text(matches.isEmpty ? "找不到" : "\(min(matchCursor + 1, matches.count))／\(matches.count) 段")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    // 上一个、下一个（R111.1）
                    HStack(spacing: 2) {
                        Button { step(-1) } label: { Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold)).frame(width: 18, height: 16) }
                            .help("上一个（⇧Return）")
                            .accessibilityLabel("上一个")
                        Button { step(1) } label: { Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).frame(width: 18, height: 16) }
                            .help("下一个（Return）")
                            .accessibilityLabel("下一个")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(matches.isEmpty)
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("清除搜索")
                        .accessibilityLabel("清除搜索")   // R160.14
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            .frame(minWidth: 150, maxWidth: 360)
            // ⌘F 聚焦搜索框（design §9.4）
            Button("搜索") { searchFocused = true }
                .keyboardShortcut("f")
                .hidden()
                .frame(width: 0)
            // ⌘G、⇧⌘G（R111.2）：没有符合的段落时禁用，不吃掉快捷键
            Button("下一个") { step(1) }
                .keyboardShortcut("g")
                .disabled(matches.isEmpty)
                .hidden()
                .frame(width: 0)
            Button("上一个") { step(-1) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(matches.isEmpty)
                .hidden()
                .frame(width: 0)
            if !detail.speakers.isEmpty {
                // 自己画的菜单（R105.5），字写目前选的那一位
                let name = { (idx: Int) in detail.speakers[idx] ?? detail.meeting.meetingLanguage.defaultSpeaker(idx) }
                FloatingMenuDropdown(speakerFilter.map(name) ?? String(localized: "所有说话者"), name: String(localized: "说话者"), bordered: true,
                                     help: String(localized: "只看某一位说话者的内容")) { [speakers = detail.speakers.keys.sorted()] in
                    // 目前选的在打开时才读（State 的值），不在建画面时复制一份
                    MenuEntry.choices([(Int?.none, String(localized: "所有说话者"))] + speakers.map { (Int?.some($0), name($0)) },
                                      selected: self.speakerFilter) { self.speakerFilter = $0 }
                }
            }
            // 原文／精简（R96）
            QuietSegmentedPicker(name: String(localized: "逐字稿"), options: [("original", String(localized: "原文")), ("clean", String(localized: "精简"))],
                                 selection: $transcriptView)
            .disabled(detail.segments.isEmpty)
            .help("精简：用整理工具去掉赘字、重复和改口的版本；播放、搜索、导出照旧用原文")
            Spacer(minLength: 0)
            // 放不下时先收起琥珀色的说明（段落上的鼠标提示照样有），再让「翻译」只留图标
            ViewThatFits(in: .horizontal) {
                trailingTools(legend: true, compact: false)
                trailingTools(legend: false, compact: false)
                trailingTools(legend: false, compact: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    /// 翻译的进度、失败（design §106.6）：翻完就收起
    /// 上方那一列右边：琥珀色的说明、翻译、用词修正
    private func trailingTools(legend: Bool, compact: Bool) -> some View {
        HStack(spacing: 10) {
            if legend && detail.segments.contains(where: \.lowConfidence) {
                Label("琥珀色是识别信心低的段落", systemImage: "circle.fill")
                    .labelStyle(SmallDotLabelStyle())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            if canTranslate {
                translationStatus.fixedSize()
                TranslationMenu(iconOnly: compact)
            }
            Button("用词修正…") { showReplace = true }
                // 转录或整理中不能改：工作完成时会整份写回逐字稿或会议记录
                .disabled(detail.segments.isEmpty || model.detailStatus?.isActive == true)
                // 禁用时写原因（R160.7）
                .help(detail.segments.isEmpty ? String(localized: "还没有逐字稿")
                      : model.detailStatus?.isActive == true ? String(localized: "正在处理这场会议，完成后才能修正用词")
                      : String(localized: "把逐字稿和会议记录里的同一个词一起改掉"))
                .fixedSize()
        }
    }

    @ViewBuilder private var translationStatus: some View {
        let t = model.transcriptTranslation
        if translateOn, t.meetingId == detail.meeting.id {
            Group {
                if case .failed(let reason) = t.status {
                    Text("翻译暂时无法使用：\(reason)").lineLimit(1).truncationMode(.tail)
                } else if t.downloadConfiguration != nil {
                    Text("正在准备翻译的语言…")
                } else if t.total > 0, t.done < t.total {
                    Text("正在翻译 \(Int(Double(t.done) / Double(t.total) * 100))%").monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// 还没有精简版（R96.2）：说明和「产生精简版」；产生中显示进度；上次失败写原因
    @ViewBuilder private var cleanPlaceholder: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let progress = model.cleaningProgress(detail.meeting.id!) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(progress.map { String(localized: "正在产生精简版 \(Int($0 * 100))%") } ?? String(localized: "正在产生精简版…"))
                }
            } else {
                Text("精简版用整理工具去掉「嗯、呃、那个」这类赘字、重复的字词和说到一半改口的部分，不改意思、不摘要。每一句的时间和说话者不变。")
                    .foregroundStyle(.secondary)
                if let failure = detail.cleanFailure {
                    Text(failure.isEmpty ? String(localized: "上次产生精简版失败。") : String(localized: "上次产生精简版失败：\(failure)"))
                        .foregroundStyle(Color.signal)
                }
                Button(detail.cleanFailure == nil ? "产生精简版" : "再试一次", systemImage: "text.badge.minus") { model.generateCleanTranscript() }
                    .disabled(model.detailStatus?.isActive == true)
                    .help(model.detailStatus?.isActive == true ? String(localized: "正在处理这场会议，完成后才能产生精简版")
                          : String(localized: "会用整理工具的额度；长的会议要几分钟"))
            }
        }
        .contentFont()
        .padding(32)
        .frame(maxWidth: 760 * scale, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 重新转录会用的模型（design §41.3）
    private var upgradeText: String {
        switch ModelStore.transcription(for: detail.meeting.meetingLanguage) {
        case .japanese:
            return String(localized: "这场会议是在模型下载好之前，用 macOS 内置识别转录的。可以用\(MeetingLanguage.uiNames(model: "turbo"))转录模型重新转录，通常比较准。")
        case .qwen: return String(localized: "这场会议是在模型下载好之前，用 macOS 内置识别转录的。可以用 Qwen3-ASR 重新转录，通常比较准。")
        default: return String(localized: "这场会议是在模型下载好之前，用 macOS 内置识别转录的。可以用 Breeze 重新转录，通常比较准。")
        }
    }

    /// 模型下载好之前用 macOS 内置识别转录的会议（design §21.17）
    private var upgradeBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.badge.magnifyingglass").foregroundStyle(Color.signal)
            Text(upgradeText)
            // 不能加 fixedSize：在 HStack 里量最小高度时会用很窄的宽度，算出很高的高度，整个窗口的内容被往上推
            Spacer()
            Button("重新转录") { model.retranscribe() }
                .primaryActionStyle()
                .help("逐字稿里改过的文字会换成新的逐字稿，说话者的名字会留着")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .font(.callout)
        .controlSize(.small)
        .background(Color.signal.opacity(0.08))
    }

    /// 说话者可能分得不够（design §24.5）：说话者识别的自我检查觉得可能把不同的人并在一起
    private var speakerHintBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.badge.gearshape").foregroundStyle(Color.signal)
            Text("说话者可能分得不够：有些不同的人可能被当成同一位。人多、吵杂或手机放在桌上录音时常发生，告诉拾音大约几个人会分得比较准。")
            // 不能加 fixedSize：理由同 upgradeBar
            Spacer()
            Button("不用了") { model.dismissSpeakerHint() }
                .help("这场会议不再提示")
            Button("重新识别说话者…") { model.requestRediarize() }
                .primaryActionStyle()
                .help("只重新分辨谁在说话，逐字稿的文字不会变")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .font(.callout)
        .controlSize(.small)
        .background(Color.signal.opacity(0.08))
    }

    /// 有待确认的校正建议时，显示在搜索列下方；可以展开依词处理（同一个词的每一处一起接受或忽略）
    private var correctionBar: some View {
        let groups = detail.correctionGroups
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "text.magnifyingglass").foregroundStyle(Color.signal)
                Text("\(pendingCorrections) 处可能听错的字，已标在逐字稿里")
                Button(showCorrectionGroups ? "收起" : "依词处理（\(groups.count) 组）") { showCorrectionGroups.toggle() }
                    .buttonStyle(.link)
                    .help("同一个词的每一处一起接受或忽略")
                Spacer()
                Button("全部忽略") { model.rejectAllCorrections() }
                // 会议页的 tint 是一般的字色（design §102.5）：主要动作的按钮自己指定青瓷绿，不然窗口在最前面时是黑底、字看不见（GitHub #39）
                Button("全部接受") { model.acceptAllCorrections() }
                    .primaryActionStyle()
                    .help("把所有建议套用到逐字稿，之后还能逐条还原")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            if showCorrectionGroups {
                Divider()
                // 组数少时照内容的高度，超过 220 才滚动（ScrollView 的理想高度是内容的高度，最多 220）
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(groups, id: \.first!.id) { group in correctionGroupRow(group) }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .controlSize(.small)
        .background(Color.signal.opacity(0.08))
    }

    /// 一组「原文 → 建议」：点文字跳到第一处
    private func correctionGroupRow(_ group: [Correction]) -> some View {
        let first = group[0]
        let ids = group.compactMap(\.id)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button {
                model.flashSegment(first.segmentId)
            } label: {
                Text("「\(first.original)」→「\(first.suggestion)」").fontWeight(.medium).meetingText()
            }
            .buttonStyle(.plain)
            .help("跳到第一处")
            Text("\(group.count) 处").foregroundStyle(.secondary).monospacedDigit()
            Text(first.reason).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            Button("忽略") { model.rejectCorrections(ids) }
                .buttonStyle(.link)
            Button(group.count > 1 ? "接受 \(group.count) 处" : "接受") { model.acceptCorrections(ids) }
                .buttonStyle(.link)
        }
        .font(.caption)
    }

    /// 一则校正建议：待确认的有接受、忽略；已接受的可以还原
    @ViewBuilder
    private func correctionLine(_ c: Correction) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if c.status == "accepted" {
                Text("已改成「\(c.suggestion)」（原本是「\(c.original)」）")
                    .foregroundStyle(.secondary)
                Button("还原") { if let id = c.id { model.revertCorrection(id) } }
                    .buttonStyle(.link)
            } else {
                Text("「\(c.original)」→「\(c.suggestion)」").fontWeight(.medium).meetingText()
                Text(c.reason).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 8)
                Button("忽略") { if let id = c.id { model.rejectCorrection(id) } }
                    .buttonStyle(.link)
                Button("接受") { if let id = c.id { model.acceptCorrection(id) } }
                    .buttonStyle(.link)
            }
        }
        .contentFont(.caption)
    }

    private func screenRow(_ screen: MeetingDocument) -> some View {
        ScreenRow(screen: screen, highlighted: screen.id == model.highlightScreen)
            .id("screen-\(screen.id ?? 0)")
    }

    @ViewBuilder
    private func row(_ segment: Segment, bookmarked: Set<Int64>) -> some View {
        let isHighlighted = segment.id == model.highlightSegment
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            // 正在播放的那一段，时间点用强调色（design §101.2）
            PlayingTimeButton(playing: playing, segment: segment)
                .frame(width: 58 * scale, alignment: .trailing)
            if let idx = segment.speaker {
                Button {
                    // 重命名说话者（R160.2）：主窗口打开同一个弹窗
                    model.renamingSpeaker = idx
                } label: {
                    // 头像加名字（design §58.2、R83.2）
                    HStack(spacing: 6) {
                        PersonAvatar(name: detail.speakerName(idx) ?? "", color: Color.speaker(idx), isMe: idx == detail.selfIdx)
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 * scale }
                        Text(detail.speakerName(idx) ?? "")
                    }
                }
                .buttonStyle(.plain)
                .contentFont(.callout, weight: .medium)
                .foregroundStyle(Color.speaker(idx))
                .frame(width: 96 * scale, alignment: .leading)
                .lineLimit(1)
                .help("点一下重命名这位说话者")
            }
            if splittingId == segment.id {
                splitEditor(segment)
            } else if editingId == segment.id {
                VStack(alignment: .trailing, spacing: 6) {
                    SegmentEditField(buffer: edit, onChange: scheduleEditDraft) { saveEdit(segment) }
                    HStack(spacing: 8) {
                        Button("取消") { cancelEdit() }
                            .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                            .keyboardShortcut(.cancelAction)
                        Button("保存") { saveEdit(segment) }
                            .buttonStyle(SheetPillButtonStyle(.primary, compact: true))
                    }
                }
            } else {
                // 每一段的校正建议（design §17.4）：待确认的标在文字上并列出，已接受的可以还原，已拒绝的不显示
                // 精简（R96）：显示精简版的文字，不标校正建议（校正对的是原文）；改过的句子没有精简版，照原文
                let clean = cleanMode ? segment.id.flatMap { detail.cleanLines[$0] } : nil
                let corrections = clean == nil ? (segment.id.flatMap { detail.correctionsBySegment[$0] } ?? []) : []
                // 译文（R132.9）：照显示方式排在原文上面、下面，或只看译文（design §106.4）
                let translated = translation(of: clean ?? segment.text)
                VStack(alignment: .leading, spacing: 4) {
                    if let translated, translationDisplay == .translationFirst { translationText(translated, primary: true, segment) }
                    if translated == nil || translationDisplay != .translationOnly {
                        let original = Text(clean.map { AttributedString($0) } ?? highlighted(segment.text, corrections: corrections,
                                                                                            current: segment.id != nil && segment.id == currentMatch))
                        Group {
                            if translated != nil && translationDisplay == .translationFirst {
                                original.contentFont(.callout).foregroundStyle(.secondary)
                            } else {
                                original.meetingText()
                            }
                        }
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onDoubleClick { startEdit(segment) }
                    }
                    if let translated, translationDisplay == .translationOnly { translationText(translated, primary: true, segment) }
                    if let translated, translationDisplay == .originalFirst { translationText(translated, primary: false, segment) }
                    ForEach(corrections) { correctionLine($0) }
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background { PlayingBackground(playing: playing, segmentId: segment.id, highlighted: isHighlighted) }
        .overlay(alignment: .leading) {
            if segment.lowConfidence {
                RoundedRectangle(cornerRadius: 1).fill(Color.signal).frame(width: 3).padding(.vertical, 6)
            }
        }
        // 标成重点的句子（R8.5）：星号画在列左边的空白，跟第一行对齐
        .overlay(alignment: .topLeading) {
            if let id = segment.id, bookmarked.contains(id) {
                Image(systemName: "star.fill")
                    .font(.system(size: 9 * scale))
                    .foregroundStyle(Color.celadon)
                    .offset(x: -14, y: 6 + 5 * scale)
                    .help("已标记")
                    .accessibilityLabel("已标记")
            }
        }
        // 自己画的菜单（R105.4、design §79）：可以选中的文字上按右键原本跳出系统的文字菜单，空白处没有菜单（GitHub #19）；
        // app 层级的事件监看比文字先收到右键，这一句的任何地方都是同一份。滑过时右边多一颗「⋯」，同记录的条目（R160.16）
        .floatingRowMenu { segmentMenu(segment) }
        .help(segment.lowConfidence ? "识别信心低，建议对照录音确认" : "")
    }

    /// 一段的译文：主要的（翻译在上、只看翻译）用一般的字，次要的（原文在上）灰色小一号；双击同样是改原文
    @ViewBuilder private func translationText(_ text: String, primary: Bool, _ segment: Segment) -> some View {
        Group {
            if primary { Text(text).meetingText() } else { Text(text).contentFont(.callout).foregroundStyle(.secondary) }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDoubleClick { startEdit(segment) }
    }

    // MARK: 拆成两句（R70、design §46.2）

    private func startSplit(_ id: Int64) {
        guard let index = detail.segments.firstIndex(where: { $0.id == id }) else { return }
        if model.detailStatus?.isActive == true {
            model.noticeMessage = String(localized: "正在处理这场会议，完成后才能改说话者")
            return
        }
        if editingId != nil { cancelEdit() }
        // 默认：下一句的说话者；下一句是同一位时用上一句的；都是同一位时新的说话者
        let current = detail.segments[index].speaker
        let next = detail.segments.dropFirst(index + 1).first?.speaker
        let previous = index > 0 ? detail.segments[index - 1].speaker : nil
        splitTarget = [next, previous].compactMap { $0 }.first { $0 != current }
        // 前半句默认照旧（R70.9）
        splitHead = current
        splitOffset = nil
        splittingId = id
    }

    /// 前半句、后半句（去掉头尾的空白）；任一边没有字是 nil（R70.2，同 `AppDatabase.splitSegment`）
    private func splitParts(_ text: String) -> (head: String, tail: String)? {
        guard let offset = splitOffset else { return nil }
        let ns = text as NSString
        guard offset > 0, offset < ns.length else { return nil }
        let blanks = CharacterSet(charactersIn: " \t\n\r\u{3000}")
        let head = ns.substring(to: offset).trimmingCharacters(in: blanks)
        let tail = ns.substring(from: offset).trimmingCharacters(in: blanks)
        return head.isEmpty || tail.isEmpty ? nil : (head, tail)
    }

    @ViewBuilder
    private func splitEditor(_ segment: Segment) -> some View {
        let parts = splitParts(segment.text)
        VStack(alignment: .leading, spacing: 6) {
            Text("在文字里点一下要拆开的地方").font(.caption).foregroundStyle(.secondary)
            SplitTextView(text: segment.text, scale: scale, offset: $splitOffset)
                .frame(minHeight: 40)
                .sheetFieldBox(focused: true)
            if let parts {
                Text("前半句：…\(String(parts.head.suffix(8)))｜后半句：\(String(parts.tail.prefix(8)))…")
                    .font(.caption).foregroundStyle(.secondary).meetingText()
            }
            // 放不下一行时，按钮换到下一行
            ViewThatFits(in: .horizontal) {
                HStack {
                    splitSpeakers(segment)
                    Spacer()
                    splitButtons(segment, enabled: parts != nil)
                }
                VStack(alignment: .leading, spacing: 6) {
                    splitSpeakers(segment)
                    HStack {
                        Spacer()
                        splitButtons(segment, enabled: parts != nil)
                    }
                }
            }
        }
    }

    /// 前半句、后半句各是谁说的（R70.1、R70.9）：其他说话者、同一位、新的说话者；自己画的菜单（R105.5）
    private func splitSpeakers(_ segment: Segment) -> some View {
        let label = { (idx: Int?) -> String in
            guard let idx else { return String(localized: "新的说话者") }
            let name = detail.speakerName(idx) ?? ""
            return idx == segment.speaker ? String(localized: "\(name)（同一位）") : name
        }
        let speakers = detail.speakers.keys.sorted()
        let choices = { (selected: Int?, pick: @escaping (Int?) -> Void) -> [MenuEntry] in
            MenuEntry.choices(speakers.map { (Int?.some($0), label($0)) }, selected: selected, pick)
                + [.divider] + MenuEntry.choices([(Int?.none, label(nil))], selected: selected, pick)
        }
        return HStack(spacing: 14) {
            HStack(spacing: 6) {
                Text("前半句是").foregroundStyle(.secondary)
                FloatingMenuDropdown(label(splitHead), name: String(localized: "前半句是"), bordered: true) {
                    choices(self.splitHead) { self.splitHead = $0 }
                }
            }
            HStack(spacing: 6) {
                Text("后半句是").foregroundStyle(.secondary)
                FloatingMenuDropdown(label(splitTarget), name: String(localized: "后半句是"), bordered: true) {
                    choices(self.splitTarget) { self.splitTarget = $0 }
                }
            }
        }
        .font(.callout)
    }

    private func splitButtons(_ segment: Segment, enabled: Bool) -> some View {
        HStack {
            Button("取消") { splittingId = nil }
                .buttonStyle(SheetPillButtonStyle(.secondary, compact: true))
                .keyboardShortcut(.cancelAction)
            Button("拆开") {
                guard let id = segment.id, let offset = splitOffset else { return }
                splittingId = nil
                // 前半句没换人就照旧（不算用户指定）
                model.splitSegment(id, at: offset, to: splitTarget, headTo: splitHead == segment.speaker ? nil : .some(splitHead))
            }
            .buttonStyle(SheetPillButtonStyle(.primary, compact: true))
            .disabled(!enabled)
        }
    }

    /// 除了 idx 以外的说话者（合并、改说话者的菜单）
    private func otherSpeakers(than idx: Int?) -> [(idx: Int, name: String)] {
        detail.speakers.keys.sorted().filter { $0 != idx }.map { ($0, detail.speakerName($0) ?? "") }
    }

    /// 一句的右键菜单（R105.4）：播放、编辑、拷贝；正式逐字稿再加拆句、改说话者、分成两场、删除、复原
    private func segmentMenu(_ segment: Segment) -> [MenuEntry] {
        var entries: [MenuEntry] = [
            .action(String(localized: "从这里播放"), icon: "play") { model.player.seek(to: segment.start) },
            .action(String(localized: "编辑这一句"), icon: "pencil") { startEdit(segment) },   // 同「拆成两句」「删除这句」用「句」（R160.8）
            .action(String(localized: "拷贝"), icon: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(segment.text, forType: .string)
            },
        ]
        // 标成重点（R8.5）：用重点标记；落在这一句的标记都算
        if let id = segment.id {
            let marks = detail.bookmarks.filter { detail.bookmarkSegmentId(at: $0.time) == id }.compactMap(\.id)
            entries.append(marks.isEmpty
                ? .action(String(localized: "标记重点"), icon: "star") { model.addBookmark(at: segment.start, label: Bookmark.sentenceLabel(segment.text)) }
                : .action(String(localized: "取消重点"), icon: "star.slash") { marks.forEach(model.deleteBookmark) })
        }
        guard let id = segment.id, segment.kind == "final" else { return entries }
        entries.append(.divider)
        // 改这句的说话者（design §24.3、R23.2）
        if !detail.speakers.isEmpty {
            entries.append(.action(String(localized: "拆成两句…"), icon: "arrow.triangle.branch") { startSplit(id) })   // R70
            entries.append(.submenu(String(localized: "这句是谁说的"), icon: "person", speakerChoices(for: [id], current: segment.speaker)))
            let run = detail.speakerRun(around: id)
            if run.count > 1 {
                entries.append(.submenu(String(localized: "这段连续的话是谁说的（\(run.count) 句）"), icon: "person.2",
                                        speakerChoices(for: run, current: segment.speaker)))
            }
        }
        // 分割会议（R90、design §64）：第一句之前没有东西，不能从第一句分
        if detail.segments.first(where: { $0.kind == "final" })?.id != id {
            entries.append(.action(String(localized: "从这里分成两场…"), icon: "rectangle.split.2x1") { model.splitMeetingRequest = id })
        }
        // 复原最近一次说话者的调整、删除（R44.4、R89）：有东西可复原才出现
        if let label = detail.speakerUndoLabel {
            entries.append(.action(String(localized: "复原：\(label)"), icon: "arrow.uturn.backward") { model.undoSpeakerEdit() })
        }
        // 删除放最后、前面分隔线（R160.8）
        entries += [.divider, .action(String(localized: "删除这句"), icon: "trash", destructive: true) { model.deleteSegment(id) }]   // R89
        return entries
    }

    private func speakerChoices(for ids: [Int64], current: Int?) -> [MenuEntry] {
        otherSpeakers(than: current).map { speaker in
            MenuEntry.action(speaker.name) { model.reassignSegments(ids, to: speaker.idx) }
        } + [.divider, .action(String(localized: "新的说话者")) { model.reassignSegments(ids, to: nil) }]
    }

    /// current：目前跳到的那一段，搜索到的字底色深一点（R111.3）
    private func highlighted(_ text: String, corrections: [Correction] = [], current: Bool = false) -> AttributedString {
        var attributed = AttributedString(text)
        // 待确认的校正建议：原文加底线和底色
        for c in corrections where c.status == "pending" {
            if let range = attributed.range(of: c.original) {
                attributed[range].underlineStyle = .single
                attributed[range].backgroundColor = Color.signal.opacity(0.2)
            }
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return attributed }
        var searchRange = attributed.startIndex..<attributed.endIndex
        while let range = attributed[searchRange].range(of: q, options: .caseInsensitive) {
            attributed[range].backgroundColor = Color.signal.opacity(current ? 0.7 : 0.35)
            searchRange = range.upperBound..<attributed.endIndex
        }
        return attributed
    }

    /// 跳到上一个（-1）、下一个（1）符合的段落，到头绕回（R111.1）
    private func step(_ delta: Int) {
        let found = matches
        guard !found.isEmpty else { return }
        matchCursor = ((matchCursor + delta) % found.count + found.count) % found.count
        currentMatch = found[matchCursor]
        matchJump += 1
    }

    private func startEdit(_ segment: Segment) {
        if model.detailStatus?.isActive == true {
            model.noticeMessage = String(localized: "正在处理这场会议，完成后才能编辑逐字稿")
            return
        }
        // 正在改别段的话，那一段的草稿不留（跟按取消一样）
        if editingId != nil && editingId != segment.id { cancelEdit() }
        edit.text = segment.text
        editingId = segment.id
    }

    private func saveEdit(_ segment: Segment) {
        let text = edit.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = segment.id, !text.isEmpty, text != segment.text { model.updateSegment(id, text: text) }
        clearEditDraft()
        editingId = nil
    }

    private func cancelEdit() {
        clearEditDraft()
        editingId = nil
    }

    private func clearEditDraft() {
        edit.draftTask?.cancel()
        model.deleteDrafts(detail.meeting.id!, prefix: "segment:")
    }

    /// 打字停 0.8 秒存一次
    private func scheduleEditDraft() {
        guard editingId != nil else { return }
        edit.draftTask?.cancel()
        edit.draftTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            saveEditDraft()
        }
    }

    /// 跟原本一样（刚开始编辑、改回原样）就不留草稿
    private func saveEditDraft() {
        guard let editingId else { return }
        let original = detail.segments.first { $0.id == editingId }?.text
        model.saveDraft(detail.meeting.id!, key: "segment:\(editingId)", text: edit.text == original ? "" : edit.text)
    }

    /// 上次没存的编辑：回到编辑状态，内容是草稿
    private func restoreEditDraft() {
        guard editingId == nil, let draft = model.latestDraft(detail.meeting.id!, prefix: "segment:"),
              let id = Int64(draft.key.dropFirst("segment:".count)),
              detail.segments.contains(where: { $0.id == id }) else { return }
        edit.text = draft.text
        editingId = id
        model.flashSegment(id)
    }
}

/// 弹窗里的次要按钮（胶囊）按了打开自己画的菜单（R105.5）：改名小窗口的「合并到…」
struct MenuPillButton: View {
    let title: String
    let help: String
    let entries: () -> [MenuEntry]
    @State private var box = MenuAnchorBox()

    var body: some View {
        Button(title) {
            if let view = box.view { FloatingMenuController.shared.show(entries(), below: view) }
        }
        .buttonStyle(SheetPillButtonStyle(.secondary))
        .background(MenuAnchor(box: box))
        .fixedSize()
        .help(help)
        #if DEBUG
        .onAppear { FloatingMenuDropdownRegistry.shared.add(title, box: box, entries: entries) }
        #endif
    }
}

struct SmallDotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1).fill(Color.signal).frame(width: 3, height: 12)
            configuration.title
        }
    }
}

/// 播放中的段落（design §21.12、GitHub #62）：只有每一列的时间点、底色读它，换段时只重画看得到的那几列
@MainActor @Observable
private final class PlayingSegment {
    var id: Int64?
}

/// 看得到的段落：一般的 class，滚动时改它不会让画面重算
private final class VisibleRows {
    var ids: Set<Int64> = []
    /// 上次自动卷到播放中的那一句的时间（syncFollowPaused 在动画跑完前不算被卷走）、动画跑完后要再判断一次
    var autoScrolledAt = Date.distantPast
    var recheckPending = false
}

/// 播放跟随（design §21.12）：订阅播放时间（每 0.1 秒变一次，不让 SwiftUI 观察，GitHub #62），算出目前的段落，换段时才更新
private struct PlaybackFollower: View {
    @Environment(AppModel.self) private var model
    let detail: MeetingDetail
    let playing: PlayingSegment
    /// 换到另一段时（卷到那一段）：新的段落、上一段、是不是跳过去的（时间轴、时间点换了位置，不是播到下一段）
    let onChange: (Int64, Int64?, Bool) -> Void
    @State private var last = LastTime()

    /// 上次收到的播放时间、跳转次数：一般的 class，改它不会让画面重算
    final class LastTime {
        var value: Double?
        var seeks = 0
    }

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onReceive(model.player.time) { follow($0) }
            .onChange(of: model.player.isPlaying) { follow(model.player.currentTime) }
            .onChange(of: detail.segments.count) { follow(model.player.currentTime) }
    }

    private func follow(_ time: Double) {
        // 播放时每次前进 0.1 秒左右（倍速 2 倍是 0.2 秒）；差得多就是换了位置
        let sought = model.player.seeks != last.seeks
        let jumped = sought || (last.value.map { abs(time - $0) > 1.5 } ?? true)
        last.value = time
        last.seeks = model.player.seeks
        let id = model.player.isPlaying || time > 0 ? detail.segmentId(at: time) : nil
        // 跳到正在播的同一句（再按一次同一个重点标记，GitHub #68）也要通知：那一句可能已经被卷出画面。
        // 只认真的换了位置（seek），不用时间差推测：主线程卡一下时差也会超过 1.5 秒，不能把用户卷走的画面拉回来
        guard playing.id != id || (sought && id != nil) else { return }
        let previous = playing.id
        if previous != id { playing.id = id }
        if let id { onChange(id, previous, jumped) }
    }
}

private struct PlayingTimeButton: View {
    let playing: PlayingSegment
    let segment: Segment

    var body: some View {
        TimeButton(time: TimeFormat.string(segment.start), seek: segment.start, highlighted: segment.id != nil && playing.id == segment.id)
    }
}

/// 一列的底：播放中的青瓷绿，从别的地方跳过来的（搜索、记录的出处）琥珀色
private struct PlayingBackground: View {
    let playing: PlayingSegment
    let segmentId: Int64?
    let highlighted: Bool

    var body: some View {
        let isPlaying = segmentId != nil && playing.id == segmentId
        RoundedRectangle(cornerRadius: 6)
            .fill(isPlaying ? Color.celadon.opacity(0.13) : highlighted ? Color.signal.opacity(0.18) : .clear)
    }
}

/// 拆成两句时放光标的文字（design §46.2）：看得到光标、选得到位置，但不能改字。位置用 UTF-16（NSString 的单位）
private struct SplitTextView: NSViewRepresentable {
    let text: String
    let scale: CGFloat
    @Binding var offset: Int?

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView()
        view.delegate = context.coordinator
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 2, height: 2)
        view.setAccessibilityLabel(String(localized: "要拆开的句子"))
        view.string = text
        view.font = .systemFont(ofSize: NSFont.systemFontSize * scale)
        view.textContainer?.widthTracksTextView = true
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.parent = self
        if view.string != text { view.string = text }
        view.font = .systemFont(ofSize: NSFont.systemFontSize * scale)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, let container = view.textContainer, let layout = view.layoutManager else { return nil }
        container.containerSize = NSSize(width: max(width - 4, 10), height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height) + 4)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SplitTextView
        init(parent: SplitTextView) { self.parent = parent }

        /// 不能改字（打字、粘贴、删除都挡掉），光标照样看得到
        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool { false }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let location = view.selectedRange().location
            parent.offset = location == NSNotFound ? nil : location
        }
    }
}

// MARK: 双击（可以选中的文字上也收得到）

extension View {
    /// 双击做某件事：可以选中的文字自己处理双击（选一个词），SwiftUI 的 onTapGesture(count: 2) 收不到（逐字稿双击进编辑，design §79）。
    /// 盖一层不接事件的透明 view，app 层级的事件监看收到第二下时交给光标下面的那一个、吃掉这一下；第一下、拖动选字照旧给文字
    func onDoubleClick(_ action: @escaping () -> Void) -> some View {
        overlay(DoubleClickCatcher(action: action))
    }
}

private struct DoubleClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ view: CatcherView, context: Context) { view.action = action }

    final class CatcherView: NSView {
        var action: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { DoubleClickRegistry.shared.add(self) }
        }
    }
}

@MainActor
private final class DoubleClickRegistry {
    static let shared = DoubleClickRegistry()
    private let views = NSHashTable<DoubleClickCatcher.CatcherView>.weakObjects()
    private var monitor: Any?

    func add(_ view: DoubleClickCatcher.CatcherView) {
        views.add(view)
        guard monitor == nil else { return }
        // 只接没按修饰键的第二下（⌘、⇧ 点是多选、延伸选中）
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard event.clickCount == 2, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                  let self, let window = event.window else { return event }
            let hit = self.views.allObjects.first { view in
                view.window === window && !view.isHiddenOrHasHiddenAncestor
                    && view.bounds.contains(view.convert(event.locationInWindow, from: nil))
            }
            guard let action = hit?.action else { return event }
            action()
            return nil
        }
    }
}

/// 编辑中那一句的文字（GitHub #66）：放在这个对象、只有输入框的 view 读。放在 TranscriptTab 的 @State 的话，
/// 每打一个字整份逐字稿（2,000 句的会议）都要重算，打字跟不上
@Observable
final class SegmentEditBuffer {
    var text = ""
    /// 存草稿的计时（打字停 0.8 秒）：不让画面观察，重排计时不会重画逐字稿
    @ObservationIgnored var draftTask: Task<Void, Never>?
}

/// 单句编辑的输入框：打字只重画自己；改了就通知存草稿（design §21.15）
private struct SegmentEditField: View {
    @Bindable var buffer: SegmentEditBuffer
    let onChange: () -> Void
    let onSubmit: () -> Void

    var body: some View {
        TextField("段落内容", text: $buffer.text, axis: .vertical).meetingText()
            .textFieldStyle(.sheet)
            .onSubmit(onSubmit)
            .onChange(of: buffer.text) { _, _ in onChange() }
    }
}
