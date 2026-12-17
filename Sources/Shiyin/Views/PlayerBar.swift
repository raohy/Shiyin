import Combine
import SwiftUI

/// 底部播放列：播放键、时间、录音时间轴（R5.3），有议题时上面加议题带（R68）
struct PlayerBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.snapshotMode) private var snapshotMode
    let detail: MeetingDetail

    var body: some View {
        let player = model.player
        let duration = max(player.duration, Double(detail.meeting.durationSeconds ?? 0))
        let topics = detail.notes.map {
            MindMap.topicRanges(notes: $0, duration: duration, untitled: MeetingLanguage.ui(zh: MindMap.topicLabel(.zh), en: MindMap.topicLabel(.en)))
        } ?? []
        HStack(alignment: .timelineCenter, spacing: 14) {
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled(!player.isLoaded)
            .help(player.isPlaying ? "暂停（空白键）" : "播放（空白键）")
            .accessibilityLabel(player.isPlaying ? String(localized: "暂停") : String(localized: "播放"))   // R160.14

            // 播放时间每 0.1 秒变一次，不让 SwiftUI 观察（GitHub #62）：AppKit 的 view 自己跟着；DEBUG 截屏画不出 AppKit 的 view，用 Text
            Group {
                if snapshotMode { Text(TimeFormat.string(player.currentTime)).font(.callout.monospacedDigit()) }
                else { PlaybackClock(time: player.time) }
            }
            .frame(width: 52, alignment: .trailing)

            VStack(spacing: 4) {
                if !topics.isEmpty {
                    TopicBand(ranges: topics, duration: duration, time: player.time,
                              card: topicCardInfo, onSeek: { seconds in player.seek(to: seconds, play: true) })
                }
                TimelineBar(segments: detail.segments,
                            reviewTimes: (detail.notes?.reviewItems ?? []).compactMap { TimeFormat.seconds($0.time) },
                            bookmarkTimes: detail.bookmarks.map(\.time),
                            screenTimes: detail.screens.compactMap(\.at),
                            duration: duration,
                            time: player.time,
                            onSeek: { seconds, play in player.seek(to: seconds, play: play) })
                    .frame(height: 30)
                    .alignmentGuide(.timelineCenter) { $0[VerticalAlignment.center] }
            }

            Text(TimeFormat.string(duration))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)

            // 自己画的菜单（R105.5、design §79）
            FloatingMenuDropdown(name: String(localized: "播放速度"), help: String(localized: "播放速度"), entries: {
                MenuEntry.choices([Float(0.75), 1, 1.25, 1.5, 2].map { ($0, speedLabel($0)) }, selected: player.rate) { player.setRate($0) }
            }) {
                Text(speedLabel(player.rate)).monospacedDigit()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .opacity(player.isLoaded ? 1 : 0.5)
    }

    private func speedLabel(_ value: Float) -> String {
        value == 1 ? "1×" : String(format: "%g×", value)
    }

    /// 议题带滑过的卡片（design §87）：那个议题的重点、这段时间说话的人（说得多的在前），卡片出现时才算
    private func topicCardInfo(_ range: MindMap.TopicRange) -> TopicCard.Info {
        let points = detail.notes.flatMap { MindMap.shownTopic($0, branch: range.branch) }?.points
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } ?? []
        var talk: [Int: Double] = [:]
        for segment in detail.segments {
            guard let speaker = segment.speaker else { continue }
            let overlap = min(segment.end, range.end) - max(segment.start, range.start)
            if overlap > 0 { talk[speaker, default: 0] += overlap }
        }
        let speakers = talk.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { detail.speakers[$0.key] ?? detail.meeting.meetingLanguage.defaultSpeaker($0.key) }
        return TopicCard.Info(points: points, speakers: speakers)
    }
}

private extension VerticalAlignment {
    /// 播放列的其他组件对齐时间轴的中间（上面有议题带时也一样）
    struct TimelineCenter: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }

    static let timelineCenter = VerticalAlignment(TimelineCenter.self)
}

/// 议题带（design §43.2、R68）：时间轴上面每个议题一段，颜色同心智图的那一支，点了从那个议题开始播放；
/// 滑过一段出现卡片（design §87、R113.3）
struct TopicBand: View {
    let ranges: [MindMap.TopicRange]
    let duration: Double
    /// 播放的位置：订阅它、换了议题才改 `current`（不让 SwiftUI 每 0.1 秒重排，GitHub #62）
    let time: CurrentValueSubject<Double, Never>
    /// 卡片的内容（重点、说话者），卡片出现时才算
    let card: (MindMap.TopicRange) -> TopicCard.Info
    let onSeek: (Double) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.snapshotMode) private var snapshotMode
    #if DEBUG
    @Environment(AppModel.self) private var model
    #endif
    /// 正在播的议题
    @State private var current: Int?
    /// 光标在哪一段、卡片开着的是哪一段
    @State private var hovered: Int?
    @State private var shown: Int?
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        // DEBUG 截屏（ImageRenderer）收不到订阅，直接用当下的位置
        let playing = snapshotMode ? topic(at: time.value) : current
        GeometryReader { geo in
            let scale = duration > 0 ? geo.size.width / CGFloat(duration) : 0
            ZStack(alignment: .topLeading) {
                ForEach(Array(ranges.enumerated()), id: \.offset) { index, range in
                    segment(range, index: index, width: max(2, CGFloat(range.end - range.start) * scale - 2), isCurrent: index == playing)
                        .offset(x: CGFloat(range.start) * scale)
                }
            }
            // 卡片在议题带上面 6 点、左边对齐那一段，超出右边时往左挪；不接点击（不挡议题带）
            .overlay(alignment: .bottomLeading) {
                if let shown, ranges.indices.contains(shown) {
                    let range = ranges[shown]
                    TopicCard(range: range, info: card(range))
                        .offset(x: min(CGFloat(range.start) * scale, max(0, geo.size.width - TopicCard.width)), y: -24)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shown)
        }
        .frame(height: 18)
        .onReceive(time) { follow($0) }
        .onChange(of: ranges.map(\.start)) { follow(time.value) }
        #if DEBUG
        .onChange(of: model.debugTopicHover) { _, index in hovered = index; shown = index }
        #endif
    }

    private func topic(at seconds: Double) -> Int? {
        ranges.firstIndex { seconds >= $0.start && seconds < $0.end }
    }

    private func follow(_ seconds: Double) {
        let index = topic(at: seconds)
        if current != index { current = index }
    }

    /// 滑过 0.3 秒后出现；卡片开着时移到另一段马上换；移开稍等一下才收（段与段之间有 2 点的空隙）
    private func hover(_ index: Int, inside: Bool) {
        hoverTask?.cancel()
        if inside {
            hovered = index
            if shown != nil { shown = index; return }
            hoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled, hovered == index { shown = index }
            }
        } else if hovered == index {
            hovered = nil
            hoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled, hovered == nil { shown = nil }
            }
        }
    }

    private func segment(_ range: MindMap.TopicRange, index: Int, width: CGFloat, isCurrent: Bool) -> some View {
        let color = Color(hex: MindMap.color(range.branch, dark: colorScheme == .dark))
        let label = "\(range.title)　\(TimeFormat.string(range.start))–\(TimeFormat.string(range.end))"  // l10n-skip：名称和时间，不用翻译
        return Button { onSeek(range.start) } label: {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(color.opacity(isCurrent ? 0.45 : 0.18))
                // 整个标题放得下，或至少放得下一两个字加「…」才写字，不然只留色块（只剩「…」看不出是什么）
                if MindMap.width(range.title, size: 11) + 10 <= width || width >= 40 {
                    Text(range.title)
                        .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 5)
                }
            }
            .frame(width: width, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover(index, inside: $0) }
        .accessibilityLabel(label)
    }
}

/// 议题带滑过的卡片（design §87、R113.3）：议题名称、时间、说话者、前几条重点
struct TopicCard: View {
    struct Info {
        var points: [String]
        var speakers: [String]
    }

    static let width: CGFloat = 300
    /// 列出几条重点（原本 3 条，卡片点不到「还有 N 条」，2026-11-25 #19 改成直接列出来）
    static let maxPoints = 8
    let range: MindMap.TopicRange
    let info: Info

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: range.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "\(TimeFormat.string(range.start))–\(TimeFormat.string(range.end))・\(TimeFormat.duration(Int((range.end - range.start).rounded())))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if !info.speakers.isEmpty {
                Text(String(localized: "说话者：\(MeetingLanguage.uiList(info.speakers))"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !info.points.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(info.points.prefix(Self.maxPoints).enumerated()), id: \.offset) { _, point in
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(verbatim: "・")
                            Text(verbatim: point).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    // 卡片不接点击、移开就收起：多的指到记录标签页（#19）
                    if info.points.count > Self.maxPoints {
                        Text("还有 \(info.points.count - Self.maxPoints) 条，在「记录」标签页的这个议题里").foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12))
                .padding(.top, 2)
            }
            Text("点一下从这里播放").font(.caption2).foregroundStyle(.tertiary).padding(.top, 2)
        }
        .padding(12)
        .frame(width: Self.width, alignment: .leading)
        .floatingPanelChrome()
    }
}

/// 录音时间轴（design §9.3）：整场会议画成一条带子，每段逐字稿一格；
/// 格子高度依说话密度变化，低信心段落是琥珀色，待确认题目在上方有标记。点击或拖动就跳播。
struct TimelineBar: View {
    let segments: [Segment]
    let reviewTimes: [Double]
    var bookmarkTimes: [Double] = []
    /// 会议中的画面（design §83.4）
    var screenTimes: [Double] = []
    let duration: Double
    /// 播放的位置（GitHub #62）：播放头、正在播的那一格由 AppKit 的 `TimelinePlayhead` 跟着画，整条带子只在资料变了才重画
    let time: CurrentValueSubject<Double, Never>
    let onSeek: (Double, Bool) -> Void
    @Environment(\.snapshotMode) private var snapshotMode

    /// 一格：时间、高度比例（说话密度）、是不是低信心
    struct Bar {
        let start: Double
        let end: Double
        let ratio: CGFloat
        let lowConfidence: Bool
    }

    /// 上方留给待确认的三角形、下方留给重点的圆点，格子画在中间
    static let markerSpace: CGFloat = 6

    /// 说话密度（每秒字数）决定格子高度，看起来像波形
    static func bars(_ segments: [Segment]) -> [Bar] {
        let densities = segments.map { Double($0.text.count) / max(0.5, $0.end - $0.start) }
        let maxDensity = max(densities.max() ?? 1, 1)
        return zip(segments, densities).map { segment, density in
            Bar(start: segment.start, end: segment.end, ratio: 0.35 + 0.65 * CGFloat(density / maxDensity), lowConfidence: segment.lowConfidence)
        }
    }

    static func rect(_ bar: Bar, size: CGSize, scale: CGFloat) -> CGRect {
        let barHeight = size.height - markerSpace * 2
        let h = barHeight * bar.ratio
        return CGRect(x: CGFloat(bar.start) * scale, y: markerSpace + (barHeight - h) / 2,
                      width: max(1.5, CGFloat(bar.end - bar.start) * scale - 1), height: h)
    }

    static func playhead(_ seconds: Double, size: CGSize, scale: CGFloat) -> CGRect {
        CGRect(x: min(size.width - 2, CGFloat(seconds) * scale), y: 0, width: 2, height: size.height)
    }

    /// 播到 seconds 时正在播的格子（低信心的照样是琥珀色，不算）：开始时间不晚于 seconds 的最后一格往前找几格
    static func playing(_ bars: [Bar], at seconds: Double) -> [Int] {
        var low = 0, high = bars.count
        while low < high {
            let mid = (low + high) / 2
            if bars[mid].start <= seconds { low = mid + 1 } else { high = mid }
        }
        return (max(0, low - 8)..<low).filter { bars[$0].end > seconds && !bars[$0].lowConfidence }
    }

    var body: some View {
        let bars = Self.bars(segments)
        GeometryReader { geo in
            Canvas { context, size in
                draw(context, size, bars: bars)
            }
            .overlay {
                if !snapshotMode {
                    TimelinePlayhead(bars: bars, duration: duration, time: time, onSeek: onSeek)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in onSeek(seconds(at: value.location.x, width: geo.size.width), false) }
                    .onEnded { value in onSeek(seconds(at: value.location.x, width: geo.size.width), true) }
            )
        }
    }

    private func seconds(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0, duration > 0 else { return 0 }
        return Double(max(0, min(x, width)) / width) * duration
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, bars: [Bar]) {
        let width = size.width, height = size.height
        let track = CGRect(x: 0, y: height / 2 - 0.5, width: width, height: 1)
        context.fill(Path(track), with: .color(.secondary.opacity(0.25)))
        guard duration > 0 else { return }
        let scale = width / CGFloat(duration)
        // DEBUG 截屏画不出 AppKit 的 view：正在播的那一格、播放头画在这里
        let playing = snapshotMode ? Set(Self.playing(bars, at: time.value)) : []
        for (i, bar) in bars.enumerated() {
            let color: Color = bar.lowConfidence ? .signal : (playing.contains(i) ? .celadon : .secondary.opacity(0.45))
            context.fill(Path(roundedRect: Self.rect(bar, size: size, scale: scale), cornerRadius: 1), with: .color(color))
        }

        // 待确认题目的位置：上方的小三角形
        for t in reviewTimes {
            let x = CGFloat(t) * scale
            var marker = Path()
            marker.move(to: CGPoint(x: x - 3.5, y: 0))
            marker.addLine(to: CGPoint(x: x + 3.5, y: 0))
            marker.addLine(to: CGPoint(x: x, y: 5))
            marker.closeSubpath()
            context.fill(marker, with: .color(.signal))
        }

        // 重点标记：下方的小圆点（R8.4）
        for t in bookmarkTimes {
            let x = CGFloat(t) * scale
            context.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: height - 5, width: 5, height: 5)), with: .color(.celadon))
        }

        // 会议中的画面：下方的小方框（像一张相片），跟重点的圆点分得开
        for t in screenTimes {
            let x = CGFloat(t) * scale
            let frame = CGRect(x: x - 3, y: height - 5.5, width: 6, height: 5)
            context.stroke(Path(roundedRect: frame, cornerRadius: 1), with: .color(.primary.opacity(0.55)), lineWidth: 1)
        }

        if snapshotMode {
            context.fill(Path(roundedRect: Self.playhead(time.value, size: size, scale: scale), cornerRadius: 1), with: .color(.celadon))
        }
    }
}

/// 时间轴上正在播的那一格（青瓷绿）和播放头（GitHub #62）：AppKit 的 view 自己订阅播放时间，播放头移到别的位置、换了格子才重画，
/// SwiftUI 不用每 0.1 秒重排整个窗口（同录音的音量条，D40）。辅助功能的「录音时间轴」也在这里，值是当下的时间
struct TimelinePlayhead: NSViewRepresentable {
    let bars: [TimelineBar.Bar]
    let duration: Double
    let time: CurrentValueSubject<Double, Never>
    let onSeek: (Double, Bool) -> Void

    func makeNSView(context: Context) -> TimelinePlayheadView { TimelinePlayheadView(time: time) }

    func updateNSView(_ view: TimelinePlayheadView, context: Context) {
        view.update(bars: bars, duration: duration, time: time, onSeek: onSeek)
    }
}

final class TimelinePlayheadView: NSView {
    private var bars: [TimelineBar.Bar] = []
    private var duration: Double = 0
    private var onSeek: ((Double, Bool) -> Void)?
    private var source: CurrentValueSubject<Double, Never>?
    private var subscription: AnyCancellable?
    private var seconds: Double = 0
    /// 上次画的：播放头的位置（半点为单位）、正在播的格子
    private var drawn: (x: Int, playing: [Int])?

    init(time: CurrentValueSubject<Double, Never>) {
        super.init(frame: .zero)
        subscribe(time)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(bars: [TimelineBar.Bar], duration: Double, time: CurrentValueSubject<Double, Never>, onSeek: @escaping (Double, Bool) -> Void) {
        self.bars = bars
        self.duration = duration
        self.onSeek = onSeek
        subscribe(time)
        drawn = nil
        needsDisplay = true
    }

    private func subscribe(_ time: CurrentValueSubject<Double, Never>) {
        guard time !== source else { return }
        source = time
        subscription = time.sink { [weak self] in self?.follow($0) }
    }

    private var scale: CGFloat { duration > 0 ? bounds.width / CGFloat(duration) : 0 }

    private func follow(_ value: Double) {
        seconds = value
        guard duration > 0 else { return }
        let state = (x: Int((TimelineBar.playhead(value, size: bounds.size, scale: scale).minX * 2).rounded()),
                     playing: TimelineBar.playing(bars, at: value))
        if let drawn, drawn.x == state.x, drawn.playing == state.playing { return }
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        drawn = nil
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard duration > 0 else { return }
        let scale = scale
        let playing = TimelineBar.playing(bars, at: seconds)
        let color = NSColor(Color.celadon)
        color.setFill()
        for i in playing {
            NSBezierPath(roundedRect: TimelineBar.rect(bars[i], size: bounds.size, scale: scale), xRadius: 1, yRadius: 1).fill()
        }
        let playhead = TimelineBar.playhead(seconds, size: bounds.size, scale: scale)
        NSBezierPath(roundedRect: playhead, xRadius: 1, yRadius: 1).fill()
        drawn = (x: Int((playhead.minX * 2).rounded()), playing: playing)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // 辅助功能：可调整的「录音时间轴」，一次前后 10 秒（同原本 SwiftUI 的写法）
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityLabel() -> String? { String(localized: "录音时间轴") }
    override func accessibilityValue() -> Any? { "\(TimeFormat.string(seconds))／\(TimeFormat.string(duration))" }   // l10n-skip：时间，不用翻译

    override func accessibilityPerformIncrement() -> Bool {
        onSeek?(seconds + 10, false)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        onSeek?(max(0, seconds - 10), false)
        return true
    }
}

/// 播放列的时间（GitHub #62）：AppKit 的 view 自己订阅播放时间、字变了才重画，SwiftUI 不用每 0.1 秒重排整个窗口。
/// 大小固定（字靠右），字变长变短都不会要求重新排版
struct PlaybackClock: NSViewRepresentable {
    let time: CurrentValueSubject<Double, Never>

    func makeNSView(context: Context) -> PlaybackClockView { PlaybackClockView(time: time) }

    func updateNSView(_ view: PlaybackClockView, context: Context) { view.subscribe(time) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PlaybackClockView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

final class PlaybackClockView: NSView {
    /// 同 SwiftUI 的 `.callout.monospacedDigit()`
    private let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
    private var text = ""
    private var source: CurrentValueSubject<Double, Never>?
    private var subscription: AnyCancellable?

    init(time: CurrentValueSubject<Double, Never>) {
        super.init(frame: .zero)
        setFrameSize(intrinsicContentSize)
        subscribe(time)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 52, height: ceil(font.ascender - font.descender + font.leading)) }

    func subscribe(_ time: CurrentValueSubject<Double, Never>) {
        guard time !== source else { return }
        source = time
        subscription = time.sink { [weak self] in self?.show($0) }
    }

    private func show(_ seconds: Double) {
        let new = TimeFormat.string(seconds)
        guard new != text else { return }
        text = new
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: bounds.width - size.width, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { text }
}
